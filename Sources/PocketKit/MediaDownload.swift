import Darwin
import Foundation
import OpenCineDJI

/// Fetches camera files over HTTP from the camera's access point (OpenCine's `/v2` route) into
/// hidden partial files, checks each size against the listing, then renames it into place
/// without overwriting anything.
enum MediaDownload {
    typealias Progress = @Sendable (_ received: UInt64, _ expected: UInt64) -> Void

    enum LocalState: Equatable {
        case missing
        case complete
        case different(UInt64)
    }

    static func localState(of destination: URL, expected: UInt64) -> LocalState {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path) else { return .missing }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        return size == expected && expected > 0 ? .complete : .different(size)
    }

    /// The listed files a selection names. Explicit names go through `ClipMatch.exact`; `today`
    /// reads the date stamp in DJI's `DJI_YYYYMMDDhhmmss_` names. Files whose names are not
    /// safe to write are left out.
    static func select(
        _ selection: DownloadSelection, in files: [MediaFile], now: Date = Date(), calendar: Calendar = .current
    ) throws -> [MediaFile] {
        switch selection {
        case .names(let names):
            return try ClipMatch.exact(names, in: files)
        case .all:
            return files.filter { isSafeName($0.filename) }
        case .today:
            let c = calendar.dateComponents([.year, .month, .day], from: now)
            let stamp = String(format: "DJI_%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
            return files.filter { isSafeName($0.filename) && $0.filename.hasPrefix(stamp) }
        }
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && Sanitize.text(name) == name
    }

    /// The listed storage first, then the other one (upstream's `DJIMediaHTTPSource` order). A
    /// Pocket 3 has a single microSD and always uses storage 0 first.
    @MainActor
    static func urls(for file: MediaFile, model: CameraModel?) -> [URL] {
        let singleSD = model?.name.localizedCaseInsensitiveContains("Pocket 3") == true
        let source = DJIMediaHTTPSource()
        let first = source.resolvedStorage(for: file, singleSDStorage: singleSD)
        return source.resources(path: MediaHTTP.deliveryPath(file), firstStorage: first).map(\.url)
    }

    /// Downloads each file in turn. A file already on disk at the listed size is skipped; one
    /// at a different size is left alone and reported. A failed file does not stop the rest;
    /// cancellation does.
    @MainActor
    static func run(
        _ files: [MediaFile], to directory: URL, model: CameraModel?,
        configuration: URLSessionConfiguration = .ephemeral,
        progress: (@Sendable (_ name: String, _ received: UInt64, _ expected: UInt64) -> Void)? = nil
    ) async throws -> [DownloadResult] {
        var results: [DownloadResult] = []
        for file in files {
            try Task.checkCancellation()
            let clip = Clip(file)
            let destination = directory.appendingPathComponent(clip.name)
            func result(_ status: DownloadResult.Status, _ error: String? = nil) -> DownloadResult {
                DownloadResult(name: clip.name, path: clip.path, store: clip.store, file: destination.path,
                               sizeBytes: file.sizeBytes, status: status, error: error)
            }
            switch localState(of: destination, expected: file.sizeBytes) {
            case .complete:
                results.append(result(.skipped))
            case .different(let size):
                results.append(result(.failed, "\(clip.name) already exists with \(size) bytes; the camera lists \(file.sizeBytes)"))
            case .missing:
                var perFile: Progress?
                if let progress { perFile = { progress(clip.name, $0, $1) } }
                do {
                    try await fetch(urls(for: file, model: model), expected: file.sizeBytes, to: destination,
                                    configuration: configuration, progress: perFile)
                    results.append(result(.downloaded))
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    results.append(result(.failed, Sanitize.text("\(error)", limit: 300)))
                }
            }
        }
        return results
    }

    static func verifySize(_ written: UInt64, expected: UInt64) throws {
        guard expected > 0, written == expected else {
            throw PocketError.downloadSize(expected: expected, got: written)
        }
    }

    /// Tries each URL in turn; a 4xx moves on to the next storage (upstream's `transferPlan` retry rule).
    static func fetch(
        _ urls: [URL], expected: UInt64, to destination: URL,
        configuration: URLSessionConfiguration = .ephemeral, progress: Progress? = nil
    ) async throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else {
            throw PocketError.fileExists(destination.lastPathComponent)
        }
        var lastError: Error = PocketError.downloadStatus(0)
        for url in urls {
            let partial = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).part")
            defer { try? manager.removeItem(at: partial) }
            do {
                let written = try await Transfer.run(
                    url, into: partial, expected: expected, configuration: configuration, progress: progress)
                try verifySize(written, expected: expected)
                guard renamex_np(partial.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                    if errno == EEXIST { throw PocketError.fileExists(destination.lastPathComponent) }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                return
            } catch PocketError.downloadStatus(let code) where (400...499).contains(code) {
                lastError = PocketError.downloadStatus(code)
            }
        }
        throw lastError
    }
}

/// Streams a GET straight to disk. Callbacks arrive on a serial queue, which is what makes the
/// unchecked sendability safe.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let file: FileHandle
    private let expected: UInt64
    private let progress: MediaDownload.Progress?
    private var written: UInt64 = 0
    private var status = 0
    private var failure: Error?
    private var continuation: CheckedContinuation<UInt64, Error>?

    private init(file: FileHandle, expected: UInt64, progress: MediaDownload.Progress?) {
        self.file = file
        self.expected = expected
        self.progress = progress
    }

    static func run(
        _ url: URL, into partial: URL, expected: UInt64,
        configuration: URLSessionConfiguration, progress: MediaDownload.Progress?
    ) async throws -> UInt64 {
        guard FileManager.default.createFile(
            atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw POSIXError(.EACCES) }
        let file = try FileHandle(forWritingTo: partial)
        defer { try? file.close() }
        let transfer = Transfer(file: file, expected: expected, progress: progress)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        configuration.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                queue.addOperation {
                    transfer.continuation = c
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler((200...299).contains(status) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        written += UInt64(data.count)
        if written > expected {
            failure = PocketError.downloadSize(expected: expected, got: written)
            dataTask.cancel()
            return
        }
        do {
            try file.write(contentsOf: data)
        } catch {
            failure = error
            dataTask.cancel()
            return
        }
        progress?(written, expected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Result<UInt64, Error>
        if let failure {
            result = .failure(failure)
        } else if !(200...299).contains(status) {
            result = .failure(status == 0 ? (error ?? PocketError.downloadStatus(0)) : PocketError.downloadStatus(status))
        } else if let error {
            result = .failure(error)
        } else {
            result = .success(written)
        }
        continuation?.resume(with: result)
        continuation = nil
    }
}
