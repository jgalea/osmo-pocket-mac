import Foundation
import PocketKit

let usage = """
usage: pocket <command> [options]

commands:
  status [--json]                  battery, mode, recording state and storage
  record [--seconds N] [--force]   record N seconds (default 3), then list the new clips
  start  [--force]                 start recording
  stop                             stop recording
  clips  [--json]                  newest clips on the camera
  photo  [--keep-mode] [--json]    take a still, switching to Photo and back if needed
  mode   [NAME] [--json]           show the capture mode, or switch to NAME
                                   (video, photo, slowmo, timelapse, hyperlapse, supernight)
  toggle [--json]                  stop if recording, else start (a still in a photo mode)
  recenter                         recenter the gimbal
  gimbal [NAME] [--json]           show the gimbal mode, or switch to NAME
                                   (follow, tilt-locked, fpv, direction-lock)
  download NAME...|--today|--all [--to DIR] [--json]
                                   copy clips over the camera's own Wi-Fi to DIR (default: current
                                   directory); this Mac is offline during the transfer
  import  [--volume PATH] [--dest DIR] [--all] [--clear] [--eject] [--yes] [--json]
                                   with the camera plugged in over USB-C, copy every clip not already
                                   on this Mac into DIR/YYYY-MM-DD (default ~/Movies/Osmo), verifying
                                   each copy by size and SHA-256; --clear then deletes the verified
                                   sources from the camera; --all also takes .LRF/.THM sidecars
  delete NAME... [--yes]           delete clips by exact name, after a y/N confirmation
  scan   [--seconds N] [--json]    find cameras over Bluetooth
  wifi-restore                     put the camera back on its own access point
  forget                           drop the cached camera address and the pinned camera
  wifi-forget                      same as forget

options:
  --name TEXT    match the camera's Bluetooth name (default "pocket")
  --yes          confirm pinning the camera on first pairing, and deletes (for scripts)
  --no-cache     skip the cached address and find the camera again
  --json         machine-readable output (status, clips, record, scan, download, delete, photo,
                 mode, toggle, gimbal)
  --verbose      progress on stderr

The first connect asks you to confirm the camera (name and model) and pins it; Wi-Fi details only
ever go to the pinned camera. Without a terminal, pass --yes.

The first connect pairs over Bluetooth and, if the camera is not on the home network yet, joins
it with the Keychain item "pocket-home-wifi" (account = Wi-Fi name, secret = password).
"""

struct Arguments {
    var command: String
    var json = false
    var force = false
    var verbose = false
    var noCache = false
    var yes = false
    var keepMode = false
    var today = false
    var all = false
    var to: String?
    var volume: String?
    var dest: String?
    var clear = false
    var eject = false
    var seconds: Double?
    var name: String?
    var clips: [String] = []

    init?(_ raw: [String]) {
        guard let first = raw.first else { return nil }
        command = first
        var rest = raw.dropFirst()[...]
        while let arg = rest.popFirst() {
            switch arg {
            case "--json": json = true
            case "--force": force = true
            case "--verbose": verbose = true
            case "--no-cache": noCache = true
            case "--yes": yes = true
            case "--keep-mode": keepMode = true
            case "--seconds":
                guard let v = rest.popFirst(), let n = Double(v), n > 0, n <= 3600 else { return nil }
                seconds = n
            case "--name":
                guard let v = rest.popFirst(), !v.isEmpty else { return nil }
                name = v
            case "--today" where command == "download": today = true
            case "--all" where command == "download" || command == "import": all = true
            case "--clear" where command == "import": clear = true
            case "--eject" where command == "import": eject = true
            case "--volume" where command == "import":
                guard let v = rest.popFirst(), !v.isEmpty else { return nil }
                volume = v
            case "--dest" where command == "import":
                guard let v = rest.popFirst(), !v.isEmpty else { return nil }
                dest = v
            case "--to" where command == "download":
                guard let v = rest.popFirst(), !v.isEmpty else { return nil }
                to = v
            default:
                guard !arg.hasPrefix("-") else { return nil }
                switch command {
                case "delete", "download": clips.append(arg)
                case "mode" where clips.isEmpty, "gimbal" where clips.isEmpty: clips.append(arg)
                default: return nil
                }
            }
        }
        if command == "download", [!clips.isEmpty, today, all].filter({ $0 }).count != 1 { return nil }
    }

    var selection: DownloadSelection {
        today ? .today : all ? .all : .names(clips)
    }
}

func fail(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}

@MainActor
func run(_ args: Arguments) async throws {
    var options = Pocket.ConnectOptions()
    if let name = args.name { options.nameFilter = name }
    if args.noCache { options.useCache = false }
    if args.verbose {
        let start = Date()
        options.log = { fail(String(format: "%6.1fs ", Date().timeIntervalSince(start)) + $0) }
    }
    if args.yes {
        options.confirmPin = { _, _ in true }
    } else if isatty(STDIN_FILENO) != 0 {
        options.confirmPin = { name, model in
            FileHandle.standardError.write(Data(
                "Pin camera \"\(name)\" (\(model)) and send your home Wi-Fi details only to it? [y/N] ".utf8))
            return ["y", "yes"].contains(readLine()?.lowercased() ?? "")
        }
    }

    switch args.command {
    case "scan":
        let found = try await Pocket.discover(seconds: args.seconds ?? 6, nameFilter: args.name)
        if args.json { return try printJSON(found) }
        if found.isEmpty { throw PocketError.notFound }
        for c in found {
            print("\(c.name)\trssi=\(c.rssi) dBm\tmodel=\(c.model)\(c.verified ? "" : "\tunverified")")
        }
    case "forget", "wifi-forget":
        Pocket.forgetWiFi()
        print("cached camera address and pinned camera cleared")
    case "download":
        try await download(args, options)
    case "import":
        try importFromVolume(args)
    case "wifi-restore":
        try await Pocket.restoreWiFi(options)
        print("camera Wi-Fi back to its own access point")
    case "status", "record", "start", "stop", "clips", "delete", "photo", "mode", "toggle", "recenter", "gimbal":
        if args.command == "delete", args.clips.isEmpty { throw UsageError() }
        if let name = args.clips.first?.lowercased() {
            if args.command == "mode", PocketMode(rawValue: name) == nil { throw UsageError() }
            if args.command == "gimbal", PocketGimbalMode(rawValue: name) == nil { throw UsageError() }
        }
        let camera = try await Pocket.connect(options)
        defer { camera.close() }
        try await runConnected(args, camera)
    default:
        throw UsageError()
    }
}

@MainActor
func runConnected(_ args: Arguments, _ camera: Pocket) async throws {
    switch args.command {
    case "status":
        let snapshot = await camera.status()
        if args.json { try printJSON(snapshot) } else { snapshot.textLines.forEach { print($0) } }
    case "clips":
        let clips = try await camera.clips()
        if args.json { try printJSON(clips) } else { clips.forEach { print($0.textLine) } }
    case "start":
        try await camera.startRecording(force: args.force)
        print("recording")
    case "stop":
        try await camera.stopRecording()
        print("stopped")
    case "record":
        let clips = try await camera.record(seconds: args.seconds ?? 3, force: args.force)
        if args.json { try printJSON(clips) } else {
            print("new clips: \(clips.count)")
            clips.forEach { print("  " + $0.textLine) }
        }
    case "photo":
        let result = try await camera.takePhoto(keepMode: args.keepMode)
        if args.json {
            try printJSON(result)
        } else {
            if result.stills.isEmpty { print("photo taken (not yet in the listing)") }
            result.stills.forEach { print($0.textLine) }
            if let after = result.modeAfter { print("mode: \(after.label)") }
        }
        if !args.keepMode, result.modeAfter != result.modeBefore {
            throw PocketError.notConfirmed("photo taken, but the camera did not return to its previous mode")
        }
    case "mode":
        if let name = args.clips.first {
            guard let target = PocketMode(rawValue: name.lowercased()) else { throw UsageError() }
            try await camera.setMode(target)
        }
        let report = await camera.modeReport()
        if args.json { return try printJSON(report) }
        print("mode: \(report.label ?? "unknown")")
        print("available: \(report.available.map(\.rawValue).joined(separator: " "))")
    case "toggle":
        let result = try await camera.toggle()
        if args.json { return try printJSON(["state": result.rawValue]) }
        print(result.rawValue)
    case "recenter":
        try await camera.recenter()
        print("gimbal recentered")
    case "gimbal":
        if let name = args.clips.first {
            guard let target = PocketGimbalMode(rawValue: name.lowercased()) else { throw UsageError() }
            try await camera.setGimbalMode(target)
        }
        let mode = await camera.gimbalMode()
        if args.json { return try printJSON(["gimbal": mode?.rawValue]) }
        print("gimbal: \(mode?.label ?? "unknown")")
    case "delete":
        let targets = try await camera.clipsToDelete(args.clips)
        targets.forEach { fail("will delete: \($0.textLine)") }
        if !args.yes {
            guard isatty(STDIN_FILENO) != 0 else { throw PocketError.notReady("pass --yes to delete without a terminal") }
            FileHandle.standardError.write(Data("Delete \(targets.count) clip(s) from the camera? [y/N] ".utf8))
            guard ["y", "yes"].contains(readLine()?.lowercased() ?? "") else {
                print("nothing deleted")
                return
            }
        }
        let results = try await camera.delete(args.clips)
        if args.json { try printJSON(results) } else {
            for r in results {
                let state = r.gone.map { $0 ? "gone" : "still on camera" } ?? "unknown (could not list again)"
                print("\(r.path)\t\(state)")
            }
        }
        if results.contains(where: { $0.gone != true }) { exit(1) }
    default:
        throw UsageError()
    }
}

struct UsageError: Error {}

final class ProgressLine: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (String, UInt64)?

    func show(_ name: String, _ received: UInt64, _ expected: UInt64) {
        let percent = expected > 0 ? received * 100 / expected : 0
        let changed = lock.withLock {
            guard last.map({ $0 != (name, percent) }) ?? true else { return false }
            last = (name, percent)
            return true
        }
        guard changed else { return }
        let end = received == expected ? "\n" : ""
        FileHandle.standardError.write(Data(
            "\r\(name)  \(percent)%  \(received / 1_048_576) / \(expected / 1_048_576) MB\(end)".utf8))
    }
}

/// Runs the download as a task that SIGINT, SIGTERM and SIGHUP cancel, so the library's rejoin
/// of the home Wi-Fi still runs before the process exits.
@MainActor
func download(_ args: Arguments, _ options: Pocket.ConnectOptions) async throws {
    let directory = URL(fileURLWithPath: args.to ?? ".", isDirectory: true)
    let line = ProgressLine()
    let work = Task { @MainActor in
        try await Pocket.download(
            args.selection, to: directory, options: options, notice: { fail($0) },
            progress: { line.show($0, $1, $2) })
    }
    let traps = [SIGINT, SIGTERM, SIGHUP].map { sig in
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            if !work.isCancelled { fail("\nstopping; rejoining the home Wi-Fi first") }
            work.cancel()
        }
        source.resume()
        return source
    }
    defer { traps.forEach { $0.cancel() } }
    let report: DownloadReport
    do {
        report = try await work.value
    } catch is CancellationError {
        fail("download stopped")
        exit(130)
    }
    if args.json {
        try printJSON(report)
    } else {
        if report.files.isEmpty { print("no clips matched") }
        for f in report.files {
            print("\(f.file)\t\(f.status.rawValue)\t\(f.sizeBytes) bytes" + (f.error.map { "\t\($0)" } ?? ""))
        }
    }
    if !report.succeeded { exit(1) }
}

func importFromVolume(_ args: Arguments) throws {
    let volume: URL
    if let path = args.volume {
        volume = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        guard CameraImport.isCameraVolume(volume) else {
            throw PocketError.notReady("no DJI_* clips under \(Sanitize.text(volume.path, limit: 1024))/DCIM")
        }
    } else {
        let found = CameraImport.volumes()
        guard !found.isEmpty else { throw PocketError.notReady("no camera volume found under /Volumes; plug the camera in over USB-C") }
        guard found.count == 1 else {
            throw PocketError.notReady("several camera volumes found, pass --volume: " + found.map { Sanitize.text($0.path, limit: 1024) }.joined(separator: ", "))
        }
        volume = found[0]
    }
    let root = args.dest.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Osmo", isDirectory: true)
    if args.clear, !args.yes, isatty(STDIN_FILENO) == 0 {
        throw PocketError.notReady("pass --yes to clear the camera without a terminal")
    }

    let report = try CameraImport.importClips(from: volume, to: root, all: args.all) { fail("importing \($0)") }
    var clearReport: ClearReport?
    if args.clear {
        let verified = report.files.filter(\.verified).count
        if verified == 0 {
            fail("nothing verified; nothing to clear")
        } else {
            var confirmed = args.yes
            if !confirmed {
                FileHandle.standardError.write(Data(
                    "Delete \(verified) verified clip(s) from the camera? [y/N] ".utf8))
                confirmed = ["y", "yes"].contains(readLine()?.lowercased() ?? "")
            }
            if confirmed { clearReport = CameraImport.clear(report) } else { fail("nothing cleared") }
        }
    }
    let ejected = args.eject ? CameraImport.eject(volume) : nil

    if args.json {
        struct Output: Encodable {
            let report: ImportReport
            let cleared: ClearReport?
            let ejected: Bool?
        }
        try printJSON(Output(report: report, cleared: clearReport, ejected: ejected))
    } else {
        for f in report.files {
            print("\(f.file)\t\(f.status.rawValue)\t\(f.sizeBytes) bytes" + (f.error.map { "\t\($0)" } ?? ""))
        }
        if report.files.isEmpty { print("no clips found") }
        print("copied \(report.copied), skipped \(report.skipped), failed \(report.failed); \(report.bytesCopied) bytes copied")
        report.folders.forEach { print("into \(Sanitize.text($0, limit: 1024))") }
        if let c = clearReport {
            print("cleared \(c.cleared.count) from the camera" + (c.clearFailed.isEmpty ? "" : ", \(c.clearFailed.count) could not be removed"))
        }
        if let ejected { print(ejected ? "ejected" : "eject failed") }
    }
    if report.failed > 0 || clearReport?.clearFailed.isEmpty == false || ejected == false { exit(1) }
}

let raw = Array(CommandLine.arguments.dropFirst())
if raw.isEmpty || ["help", "--help", "-h"].contains(raw[0]) {
    print(usage)
    exit(0)
}
guard let parsed = Arguments(raw) else {
    fail(usage)
    exit(2)
}
do {
    try await run(parsed)
} catch is UsageError {
    fail(usage)
    exit(2)
} catch {
    fail("error: \(Sanitize.text("\(error)", limit: 400))")
    exit(1)
}
