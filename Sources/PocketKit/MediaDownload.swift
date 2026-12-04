import Darwin
import Foundation

/// Fetches one camera file over HTTP into a hidden partial file next to the destination, checks
/// its size against the listing, then renames it into place without overwriting anything.
enum MediaDownload {
    typealias Progress = @Sendable (_ received: UInt64, _ expected: UInt64) -> Void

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
