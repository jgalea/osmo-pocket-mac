import CryptoKit
import Foundation

public struct ImportResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case copied, skipped, failed }

    public let file: String
    public let source: String
    public let status: Status
    public let sizeBytes: UInt64
    public let destination: String?
    public let error: String?

    /// The copy on this Mac matches the source by size and SHA-256. Only these sources may be cleared.
    public var verified: Bool { status != .failed }
}

public struct ImportReport: Codable, Equatable, Sendable {
    public let volume: String
    public let destination: String
    public let files: [ImportResult]
    public let copied: Int
    public let skipped: Int
    public let failed: Int
    public let bytesCopied: UInt64
    public let folders: [String]

    public init(volume: String, destination: String, files: [ImportResult]) {
        self.volume = volume
        self.destination = destination
        self.files = files
        copied = files.filter { $0.status == .copied }.count
        skipped = files.filter { $0.status == .skipped }.count
        failed = files.filter { $0.status == .failed }.count
        bytesCopied = files.filter { $0.status == .copied }.reduce(0) { $0 + $1.sizeBytes }
        folders = Set(files.compactMap { $0.destination.map { ($0 as NSString).deletingLastPathComponent } }).sorted()
    }
}

public struct ClearReport: Codable, Equatable, Sendable {
    public let cleared: [String]
    public let clearFailed: [String]
}

public enum CameraImport {
    static let mediaExtensions: Set<String> = ["mp4", "jpg", "jpeg", "dng"]
    static let sidecarExtensions: Set<String> = ["lrf", "thm"]

    /// Mounted volumes under `root` that look like a DJI camera card, found by their contents.
    public static func volumes(under root: URL = URL(fileURLWithPath: "/Volumes")) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey])) ?? []
        return entries.filter { entry in
            let values = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            return values?.isSymbolicLink != true && values?.isDirectory == true && isCameraVolume(entry)
        }.sorted { $0.path < $1.path }
    }

    public static func isCameraVolume(_ volume: URL) -> Bool {
        !clips(on: volume, all: true, limit: 1).isEmpty
    }

    /// DJI_* files under DCIM, media only unless `all` also takes the proxy and thumbnail sidecars.
    public static func clips(on volume: URL, all: Bool, limit: Int = .max) -> [URL] {
        let dcim = volume.appendingPathComponent("DCIM", isDirectory: true)
        guard !isSymlink(dcim), let walker = FileManager.default.enumerator(
            at: dcim, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        else { return [] }
        var found: [URL] = []
        for case let url as URL in walker {
            if isSymlink(url) { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  url.lastPathComponent.uppercased().hasPrefix("DJI_") else { continue }
            let ext = url.pathExtension.lowercased()
            guard mediaExtensions.contains(ext) || (all && sidecarExtensions.contains(ext)) else { continue }
            found.append(url)
            if found.count >= limit { break }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// YYYY-MM-DD from a name like DJI_20261205125911_0003_D.MP4, else the file's creation date.
    public static func dateFolder(for file: URL) -> String {
        let name = file.lastPathComponent
        let digits = name.dropFirst(4).prefix(8)
        if name.uppercased().hasPrefix("DJI_"), digits.count == 8, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
           let y = Int(digits.prefix(4)), let m = Int(digits.dropFirst(4).prefix(2)), let d = Int(digits.suffix(2)),
           DateComponents(calendar: Calendar(identifier: .gregorian), year: y, month: m, day: d).isValidDate,
           y >= 2000
        {
            return String(format: "%04d-%02d-%02d", y, m, d)
        }
        let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: created)
    }

    public static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    static func resolved(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func isInside(_ path: String, _ parent: String) -> Bool {
        path == parent || path.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
    }

    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        var x = stat(), y = stat()
        guard stat(a.path, &x) == 0, stat(b.path, &y) == 0 else { return false }
        return x.st_dev == y.st_dev && x.st_ino == y.st_ino
    }

    /// Refuses a destination that overlaps the volume, and a symlinked DCIM, so a copy can never be its own source.
    static func preflight(volume: URL, root: URL) throws {
        guard !isSymlink(volume.appendingPathComponent("DCIM", isDirectory: true)) else {
            throw PocketError.notReady("DCIM is a symbolic link; refusing to import from it")
        }
        let v = resolved(volume).lowercased(), d = resolvedAllowingMissing(root).lowercased()
        if isInside(d, v) || isInside(v, d) {
            throw PocketError.notReady("the destination and the camera volume overlap; choose a destination outside the volume")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// Resolves the nearest existing parent, then appends the components that don't exist yet.
    static func resolvedAllowingMissing(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            tail.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        return tail.reduce(resolved(existing)) { ($0 as NSString).appendingPathComponent($1) }
    }

    public static func importClips(
        from volume: URL, to root: URL, all: Bool = false, progress: (String) -> Void = { _ in }
    ) throws -> ImportReport {
        try preflight(volume: volume, root: root)
        let results = clips(on: volume, all: all).map { source -> ImportResult in
            let name = source.lastPathComponent
            let safe = Sanitize.text(name, limit: 1024)
            guard safe == name else {
                return ImportResult(file: safe, source: safe, status: .failed, sizeBytes: 0, destination: nil,
                                    error: "file name has characters outside printable ASCII; skipped")
            }
            progress(name)
            return importOne(source, root: root)
        }
        return ImportReport(volume: volume.path, destination: root.path, files: results)
    }

    static func importOne(_ source: URL, root: URL) -> ImportResult {
        let name = source.lastPathComponent
        let folder = root.appendingPathComponent(dateFolder(for: source), isDirectory: true)
        var final = folder.appendingPathComponent(name)
        func result(_ status: ImportResult.Status, _ size: UInt64, _ error: String? = nil) -> ImportResult {
            ImportResult(file: name, source: source.path, status: status, sizeBytes: size,
                         destination: status == .failed ? nil : final.path, error: error)
        }
        let fm = FileManager.default
        var part: URL?
        defer { if let part { try? fm.removeItem(at: part) } }
        do {
            let size = try fileSize(source)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if fm.fileExists(atPath: final.path) {
                if sameFile(source, final) {
                    return result(.failed, size, "the destination is the source file itself; skipped")
                }
                let sourceHash = try sha256(source)
                if try fileSize(final) == size, try sha256(final) == sourceHash { return result(.skipped, size) }
                let ext = (name as NSString).pathExtension
                let stem = (name as NSString).deletingPathExtension
                final = folder.appendingPathComponent("\(stem)-\(sourceHash.prefix(8))" + (ext.isEmpty ? "" : ".\(ext)"))
                if fm.fileExists(atPath: final.path) {
                    if sameFile(source, final) {
                        return result(.failed, size, "the destination is the source file itself; skipped")
                    }
                    if try fileSize(final) == size, try sha256(final) == sourceHash { return result(.skipped, size) }
                    return result(.failed, size, "a different file named \(final.lastPathComponent) is already in \(folder.lastPathComponent); not overwritten")
                }
            }
            let partFile = folder.appendingPathComponent(".\(final.lastPathComponent).part")
            part = partFile
            try? fm.removeItem(at: partFile)
            let sourceHash = try copy(source, to: partFile)
            guard try fileSize(partFile) == size, try sha256(partFile) == sourceHash, try fileSize(source) == size else {
                return result(.failed, size, "copy did not match the source (size or SHA-256)")
            }
            try fm.moveItem(at: partFile, to: final)
            part = nil
            return result(.copied, size)
        } catch {
            return result(.failed, 0, Sanitize.text("\(error.localizedDescription)", limit: 200))
        }
    }

    /// Copies in chunks and returns the SHA-256 of what was read from the source.
    static func copy(_ source: URL, to part: URL) throws -> String {
        guard FileManager.default.createFile(atPath: part.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: part)
        defer { try? input.close(); try? output.close() }
        var hasher = SHA256()
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fileSize(_ url: URL) throws -> UInt64 {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
    }

    /// Deletes only the sources whose copy verified, and only while the source still has the size that was verified.
    /// A cleared media file takes its same-stem proxy and thumbnail sidecars with it.
    public static func clear(_ report: ImportReport) -> ClearReport {
        var cleared: [String] = []
        var failed: [String] = []
        var removed: Set<String> = []
        let volume = resolved(URL(fileURLWithPath: report.volume))
        let unverified = Set(report.files.filter { !$0.verified }.map(\.source))
        for file in report.files where file.verified {
            let url = URL(fileURLWithPath: file.source)
            if removed.contains(url.path) { continue }
            do {
                guard isInside(resolved(url), volume), !isSymlink(url),
                      !(file.destination.map { sameFile(url, URL(fileURLWithPath: $0)) } ?? false)
                else { throw CocoaError(.fileReadUnknown) }
                guard try fileSize(url) == file.sizeBytes else { throw CocoaError(.fileReadUnknown) }
                try FileManager.default.removeItem(at: url)
                removed.insert(url.path)
                cleared.append(file.file)
            } catch {
                failed.append(file.file)
                continue
            }
            guard mediaExtensions.contains(url.pathExtension.lowercased()) else { continue }
            for sidecar in sidecars(of: url) where !unverified.contains(sidecar.path) && !removed.contains(sidecar.path) {
                guard isInside(resolved(sidecar), volume), !isSymlink(sidecar),
                      (try? sidecar.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      (try? FileManager.default.removeItem(at: sidecar)) != nil
                else { continue }
                removed.insert(sidecar.path)
                cleared.append(sidecar.lastPathComponent)
            }
        }
        return ClearReport(cleared: cleared, clearFailed: failed)
    }

    static func sidecars(of media: URL) -> [URL] {
        let folder = media.deletingLastPathComponent()
        let stem = media.deletingPathExtension().lastPathComponent.lowercased()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter {
            let n = $0 as NSString
            return n.deletingPathExtension.lowercased() == stem && sidecarExtensions.contains(n.pathExtension.lowercased())
        }.sorted().map { folder.appendingPathComponent($0) }
    }

    public static func eject(_ volume: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["eject", volume.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
