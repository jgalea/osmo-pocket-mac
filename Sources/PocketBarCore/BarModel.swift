import Foundation
import PocketKit

public enum BarAction: Equatable, Sendable {
    case toggleRecording, takePhoto, recenter, videoMode, photoMode, refresh, quit
}

public struct BarState: Equatable, Sendable {
    public var snapshot: CameraSnapshot?
    public var connecting = false
    public var busy: String?
    public var error: String?
    /// A failed menu action. Polling never touches it; it clears on the next action or after a while.
    public var actionError: String?

    public init(snapshot: CameraSnapshot? = nil, connecting: Bool = false, busy: String? = nil, error: String? = nil,
                actionError: String? = nil) {
        self.snapshot = snapshot
        self.connecting = connecting
        self.busy = busy
        self.error = error
        self.actionError = actionError
    }

    public var isRecording: Bool { snapshot?.isRecording == true }
}

public struct IconSpec: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case unreachable, idle, recording }
    public let kind: Kind
    public let symbol: String
    public let title: String?
    public let tooltip: String
}

public struct MenuItem: Equatable, Sendable {
    public let action: BarAction
    public let title: String
    public let enabled: Bool
    public let checked: Bool
}

public struct BarModel: Equatable, Sendable {
    public let icon: IconSpec
    public let statusLines: [String]
    public let errorLine: String?
    public let groups: [[MenuItem]]

    public static func make(_ state: BarState) -> BarModel {
        let snap = state.snapshot
        let busy = state.busy != nil
        let reachable = snap != nil
        let recording = state.isRecording
        let known = snap?.isRecording != nil

        var lines: [String] = []
        if let snap {
            var head = [snap.model]
            if let mode = snap.mode { head.append(mode) }
            if let b = snap.batteryPercent { head.append("\(b)%" + (snap.charging ? " charging" : "")) }
            lines.append(head.joined(separator: " \u{00B7} "))
            if recording {
                var rec = "Recording \(formatElapsed(snap.recordElapsedSeconds))"
                if let left = snap.recordRemainingSeconds { rec += ", \(formatElapsed(left)) left" }
                lines.append(rec)
            }
        } else {
            lines.append(state.connecting ? "Looking for the camera..." : "Camera not reachable")
        }
        if let working = state.busy { lines.append(working) }

        let icon: IconSpec
        if recording, let snap {
            icon = IconSpec(kind: .recording, symbol: "record.circle.fill",
                            title: "REC \(formatElapsed(snap.recordElapsedSeconds))",
                            tooltip: "Recording")
        } else if let snap {
            icon = IconSpec(kind: .idle, symbol: "video",
                            title: snap.batteryPercent.map { "\($0)%" },
                            tooltip: "Camera ready")
        } else {
            icon = IconSpec(kind: .unreachable, symbol: "video.slash", title: nil,
                            tooltip: "Camera not reachable")
        }

        let ready = reachable && known && !busy
        let record = MenuItem(
            action: .toggleRecording,
            title: recording ? "Stop Recording" : "Start Recording",
            enabled: ready && (recording || snap?.isPhotoMode == false),
            checked: false)
        let still = ready && !recording
        let groups = [
            [record,
             MenuItem(action: .takePhoto, title: "Take Photo", enabled: still, checked: false),
             MenuItem(action: .recenter, title: "Recenter Gimbal", enabled: reachable && !busy, checked: false)],
            [MenuItem(action: .videoMode, title: "Video Mode", enabled: still, checked: snap?.mode == "Video"),
             MenuItem(action: .photoMode, title: "Photo Mode", enabled: still, checked: snap?.isPhotoMode == true)],
            [MenuItem(action: .refresh, title: "Refresh", enabled: !state.connecting && !busy, checked: false),
             MenuItem(action: .quit, title: "Quit Pocket Bar", enabled: true, checked: false)],
        ]
        return BarModel(icon: icon, statusLines: lines, errorLine: state.actionError ?? state.error, groups: groups)
    }
}

public func formatElapsed(_ seconds: Int) -> String {
    let s = max(0, seconds)
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

public enum PollSchedule {
    /// Seconds to wait before the next poll. A reachable camera is polled steadily; an
    /// unreachable one is retried with a doubling delay so an off camera is left alone.
    public static func delay(reachable: Bool, recording: Bool, failures: Int) -> TimeInterval {
        if reachable { return recording ? 2 : 4 }
        return min(10 * pow(2, Double(min(max(failures, 0), 4))), 120)
    }
}

/// A PocketKit error in words for the menu.
public func plainMessage(for error: Error) -> String {
    if let e = error as? PocketError {
        switch e {
        case .notFound, .pinnedCameraAbsent:
            return "Camera not found. Switch it on and keep it in range."
        case .bluetoothUnavailable:
            return "Bluetooth is unavailable. Turn it on and allow Pocket Bar in System Settings > Privacy & Security."
        case .pinNotConfirmed:
            return "This camera isn't paired yet. Run `pocket status` in Terminal once to pair it."
        default:
            break
        }
    }
    let text = Sanitize.text("\(error)", limit: 160)
    return text.isEmpty ? "Something went wrong talking to the camera." : text
}
