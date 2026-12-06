import Foundation
import PocketKit
import Testing
@testable import PocketBarCore

@Suite struct BarModelTests {
    func snapshot(recording: Bool? = false, photo: Bool = false, battery: Int? = 79,
                  elapsed: Int = 0, mode: String? = "Video") -> CameraSnapshot {
        var json: [String: Any] = [
            "model": "Osmo Pocket 4", "host": "camera.example", "charging": false,
            "recordElapsedSeconds": elapsed, "isPhotoMode": photo,
        ]
        if let recording { json["isRecording"] = recording }
        if let battery { json["batteryPercent"] = battery }
        if let mode { json["mode"] = mode }
        return try! JSONDecoder().decode(CameraSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func item(_ model: BarModel, _ action: BarAction) -> MenuItem {
        model.groups.flatMap { $0 }.first { $0.action == action }!
    }

    @Test func unreachableShowsSlashedIconAndDisablesCameraActions() {
        let model = BarModel.make(BarState(error: "Camera not found."))
        #expect(model.icon.kind == .unreachable)
        #expect(model.icon.title == nil)
        #expect(model.statusLines == ["Camera not reachable"])
        #expect(model.errorLine == "Camera not found.")
        for action in [BarAction.toggleRecording, .takePhoto, .recenter, .videoMode, .photoMode] {
            #expect(!item(model, action).enabled)
        }
        #expect(item(model, .refresh).enabled)
        #expect(item(model, .quit).enabled)
    }

    @Test func idleShowsBatteryAndOffersRecord() {
        let model = BarModel.make(BarState(snapshot: snapshot()))
        #expect(model.icon.kind == .idle)
        #expect(model.icon.title == "79%")
        #expect(model.statusLines == ["Osmo Pocket 4 \u{00B7} Video \u{00B7} 79%"])
        #expect(item(model, .toggleRecording).title == "Start Recording")
        #expect(item(model, .toggleRecording).enabled)
        #expect(item(model, .videoMode).checked)
        #expect(!item(model, .photoMode).checked)
    }

    @Test func recordingIsRedWithTimerAndLocksOutOtherActions() {
        let model = BarModel.make(BarState(snapshot: snapshot(recording: true, elapsed: 75)))
        #expect(model.icon.kind == .recording)
        #expect(model.icon.title == "REC 1:15")
        #expect(model.statusLines.contains("Recording 1:15"))
        #expect(item(model, .toggleRecording).title == "Stop Recording")
        #expect(item(model, .toggleRecording).enabled)
        #expect(!item(model, .takePhoto).enabled)
        #expect(!item(model, .videoMode).enabled)
        #expect(!item(model, .photoMode).enabled)
        #expect(item(model, .recenter).enabled)
    }

    @Test func photoModeCannotStartRecording() {
        let model = BarModel.make(BarState(snapshot: snapshot(photo: true, mode: "Photo")))
        #expect(!item(model, .toggleRecording).enabled)
        #expect(item(model, .takePhoto).enabled)
        #expect(item(model, .photoMode).checked)
    }

    @Test func unknownRecordingStateDisablesControls() {
        let model = BarModel.make(BarState(snapshot: snapshot(recording: nil)))
        #expect(!item(model, .toggleRecording).enabled)
        #expect(!item(model, .takePhoto).enabled)
    }

    @Test func busyDisablesActionsAndShowsProgress() {
        let model = BarModel.make(BarState(snapshot: snapshot(), busy: "Taking photo..."))
        #expect(model.statusLines.last == "Taking photo...")
        #expect(!item(model, .toggleRecording).enabled)
        #expect(!item(model, .refresh).enabled)
    }

    @Test func actionErrorShowsAndOutranksTheConnectionError() {
        let snap = snapshot()
        let model = BarModel.make(BarState(snapshot: snap, actionError: "Photo failed."))
        #expect(model.errorLine == "Photo failed.")
        #expect(BarModel.make(BarState(snapshot: snap, error: "Lost contact.", actionError: "Photo failed.")).errorLine == "Photo failed.")
        #expect(BarModel.make(BarState(snapshot: snap, error: "Lost contact.")).errorLine == "Lost contact.")
    }

    @Test func connectingIsDescribed() {
        let model = BarModel.make(BarState(connecting: true))
        #expect(model.statusLines == ["Looking for the camera..."])
        #expect(!item(model, .refresh).enabled)
    }

    @Test func elapsedFormatting() {
        #expect(formatElapsed(0) == "0:00")
        #expect(formatElapsed(59) == "0:59")
        #expect(formatElapsed(3725) == "1:02:05")
        #expect(formatElapsed(-4) == "0:00")
    }

    @Test func pollingBacksOffWhileUnreachableAndStaysSteadyWhenReachable() {
        #expect(PollSchedule.delay(reachable: true, recording: false, failures: 0) == 4)
        #expect(PollSchedule.delay(reachable: true, recording: true, failures: 0) == 2)
        let delays = (0..<8).map { PollSchedule.delay(reachable: false, recording: false, failures: $0) }
        #expect(delays == [10, 20, 40, 80, 120, 120, 120, 120])
    }

    @Test func errorsReadInPlainWords() {
        #expect(plainMessage(for: PocketError.notFound).hasPrefix("Camera not found"))
        #expect(plainMessage(for: PocketError.notReady("camera is already recording; not touching it"))
            == "camera is already recording; not touching it")
        #expect(plainMessage(for: PocketError.pinNotConfirmed("x")).contains("pocket status"))
    }
}
