import Foundation
import OpenCineDJI

public enum PocketError: Error, CustomStringConvertible, Sendable {
    case bluetoothUnavailable(String)
    case notFound
    case noService
    case pairingRejected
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

    public var description: String {
        switch self {
        case .bluetoothUnavailable(let s): "Bluetooth unavailable: \(s)"
        case .notFound: "no DJI camera found"
        case .noService: "camera has no fff0/fff4/fff5 service"
        case .pairingRejected:
            "camera rejected pairing: close DJI Mimo on any phone connected to it, then retry and accept any pairing prompt on the camera screen"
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
        charging = s.charging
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
