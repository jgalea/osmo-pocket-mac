import Foundation
import OpenCineDJI

public enum PocketError: Error, CustomStringConvertible, Sendable {
    case bluetoothUnavailable(String)
    case notFound
    case noService
    case pairingRejected(UInt8)
    case identityRefused(UInt8)
    case approvalNotGiven
    case pairingDeferred
    case disconnected(String)
    case timeout(String)
    case notOnNetwork
    case notReady(String)
    case notConfirmed(String)
    case ambiguousCamera([String])
    case pinnedCameraAbsent
    case pinNotConfirmed(String)
    case mediaListTooLarge
    case noClipNamed
    case clipNotFound(String)
    case clipAmbiguous(String)
    case clipNotDeletable(String)
    case fileExists(String)
    case downloadStatus(Int)
    case downloadSize(expected: UInt64, got: UInt64)
    case accessPointRefused(String, UInt8)
    case accessPointInvalid(String)
    case wifiUnavailable(String)
    case notOnHomeNetwork(String)
    case accessPointJoin(String)
    case noCameraAddress

    public var description: String {
        switch self {
        case .bluetoothUnavailable(let s): "Bluetooth unavailable: \(s)"
        case .notFound: "no DJI camera found"
        case .noService: "camera has no fff0/fff4/fff5 service"
        case .pairingRejected(let code):
            String(format: "camera refused this app's pairing (07/45 code %02x). Run Reset Connection on the camera, then retry and accept the prompt on its screen", code)
        case .identityRefused(let code):
            String(format: "camera refused its Wi-Fi identity read (07/07 status %02x): it does not trust this app yet. Run again and tap accept on the camera's pairing prompt", code)
        case .approvalNotGiven:
            "the camera's pairing prompt closed without approval (07/46 02). Run again with the camera screen on and tap accept as soon as the prompt appears"
        case .pairingDeferred: "camera kept deferring pairing; retry in a moment"
        case .disconnected(let s): "disconnected: \(s)"
        case .timeout(let s): "timed out waiting for \(s)"
        case .notOnNetwork: "the camera joined the home network but no verified datalink appeared within 60 s"
        case .notReady(let s): s
        case .notConfirmed(let s): s
        case .ambiguousCamera(let names):
            "several DJI cameras in range (\(names.map { Sanitize.text($0) }.joined(separator: ", "))); pick one with --name"
        case .pinnedCameraAbsent:
            "the pinned camera is not in range; switch it on, or run `pocket forget` to pair a different one"
        case .pinNotConfirmed(let s): s
        case .mediaListTooLarge: "the camera's media list exceeded the size limit"
        case .noClipNamed: "name at least one clip"
        case .clipNotFound(let s): "no clip named exactly \"\(s)\" in the camera's listing; nothing was changed"
        case .clipAmbiguous(let s): "\"\(s)\" is on both storages; nothing was changed"
        case .clipNotDeletable(let s): "\"\(s)\" has no unique handle the camera vouched for; nothing was changed"
        case .fileExists(let s): "\(s) already exists"
        case .downloadStatus(let code): "camera answered HTTP \(code)"
        case .downloadSize(let expected, let got): "download size \(got) bytes does not match the listing's \(expected)"
        case .accessPointRefused(let what, let code):
            String(format: "camera refused to share its Wi-Fi %@ (status %02x)", what, code)
        case .accessPointInvalid(let s): "camera Wi-Fi details unusable: \(s)"
        case .wifiUnavailable(let s): "this Mac's Wi-Fi is unavailable: \(s)"
        case .notOnHomeNetwork(let s): s
        case .accessPointJoin(let s): "could not join the camera's Wi-Fi: \(s)"
        case .noCameraAddress: "joined the camera's Wi-Fi but got no 192.168.2.x address"
        }
    }
}

public struct DiscoveredCamera: Codable, Equatable, Sendable {
    public let name: String
    public let rssi: Int
    public let model: String
    public let modelId: Int?
    public let id: String
    public let verified: Bool
}

public struct CameraSnapshot: Codable, Equatable, Sendable {
    public var model: String
    public var host: String
    public var batteryPercent: Int?
    public var charging: Bool
    public var mode: String?
    public var isRecording: Bool?
    public var recordElapsedSeconds: Int
    public var recordRemainingSeconds: Int?
    public var storageFreeMB: Int?
    public var storageTotalMB: Int?
    public var isPhotoMode: Bool

    init(model: String, host: String, status s: CameraStatus) {
        self.model = Sanitize.text(model)
        self.host = host
        batteryPercent = s.batteryPercent >= 0 ? s.batteryPercent : nil
        charging = s.chargingReading == true
        mode = s.shootingMode >= 0 ? Sanitize.text(s.shootingModeLabel) : nil
        isRecording = s.recordingReported ? s.isRecording : nil
        recordElapsedSeconds = s.recordElapsedSec
        recordRemainingSeconds = s.recordRemainingSec > 0 ? s.recordRemainingSec : nil
        if s.storageTotalMb > 0 {
            storageFreeMB = s.storageFreeMb
            storageTotalMB = s.storageTotalMb
        } else if s.sdTotalMb > 0 {
            storageFreeMB = s.sdFreeMb
            storageTotalMB = s.sdTotalMb
        }
        isPhotoMode = s.isPhoto
    }

    public var textLines: [String] {
        var lines = [
            "model:      \(model)",
            "battery:    \(batteryPercent.map { "\($0)%" } ?? "unknown")\(charging ? " (charging)" : "")",
            "mode:       \(mode ?? "unknown")",
            "recording:  \(isRecording.map { $0 ? "yes (\(recordElapsedSeconds)s)" : "no" } ?? "unknown")",
        ]
        if let free = storageFreeMB, let total = storageTotalMB {
            lines.append("storage:    \(free) / \(total) MB free")
        } else {
            lines.append("storage:    unknown")
        }
        if let left = recordRemainingSeconds { lines.append("rec left:   \(left)s") }
        return lines
    }
}

public struct Clip: Codable, Equatable, Hashable, Sendable {
    public enum Store: String, Codable, Sendable { case sd, internalStorage = "internal" }

    public let path: String
    public let name: String
    public let store: Store
    public let durationSeconds: Int
    public let sizeBytes: UInt64
    public let isVideo: Bool

    init(_ file: MediaFile) {
        path = Sanitize.text(file.path, limit: 512)
        name = Sanitize.text(file.filename, limit: 128)
        store = file.storage == 1 ? .internalStorage : .sd
        durationSeconds = file.durationSeconds
        sizeBytes = file.sizeBytes
        isVideo = MediaManifest.videoExtensions.contains(file.fileExtension)
    }

    var key: String { "\(store.rawValue):\(path)" }

    public var textLine: String {
        "\(path)\t\(durationSeconds)s\t\(sizeBytes / 1_048_576) MB\t\(store.rawValue)"
    }
}

public struct DeleteResult: Codable, Equatable, Sendable {
    public let name: String
    public let path: String
    public let store: Clip.Store
    /// The camera acknowledged the delete command.
    public let acknowledged: Bool
    /// Absent from a fresh listing afterwards; nil when that listing failed.
    public let gone: Bool?
}

public enum DownloadSelection: Equatable, Sendable {
    case names([String])
    case today
    case all
}

public struct DownloadResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case downloaded, skipped, failed }

    public let name: String
    public let path: String
    public let store: Clip.Store
    public let file: String
    public let sizeBytes: UInt64
    public let status: Status
    public let error: String?
}

public struct DownloadReport: Codable, Equatable, Sendable {
    public let directory: String
    public let files: [DownloadResult]
    /// This Mac is back on the home Wi-Fi.
    public let homeRestored: Bool

    public var succeeded: Bool { homeRestored && !files.contains { $0.status == .failed } }
}
