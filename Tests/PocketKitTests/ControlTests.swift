import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

@MainActor
@Suite struct ControlTests {
    let earlier = MediaFile(path: "/DCIM/DJI_001/DJI_20260101120000_0001_D.MP4", thumbPath: "", handle: 0x101, storage: 1)
    let still = MediaFile(path: "/DCIM/DJI_001/DJI_20260101120100_0002_D.JPG", thumbPath: "", handle: 0x102, storage: 1)

    func connect(_ cam: FakeCamera) async throws -> Pocket {
        let link = Datalink(host: FakeCamera.host, pairingToken: "osmo", port: cam.port, pokePort: nil)
        try await link.open(register: false)
        let pocket = Pocket(link: link, host: FakeCamera.host, model: nil)
        pocket.ackTimeout = 0.5
        pocket.confirmTimeout = 0.5
        pocket.modeTimeout = 1
        pocket.stillTimeout = 2
        pocket.stopTimeout = 3
        return pocket
    }

    func sent(_ cam: FakeCamera, _ set: UInt8, _ id: UInt8) -> [[UInt8]] {
        cam.commands.filter { $0.cmdSet == set && $0.cmdId == id }.map(\.payload)
    }

    @Test func statusReportsBatteryAndCharging() async throws {
        let cam = try FakeCamera()
        cam.battery = (79, true)
        let pocket = try await connect(cam)
        defer { pocket.close() }
        let s = await pocket.status(timeout: 2)
        #expect(s.batteryPercent == 79)
        #expect(s.charging)
        #expect(s.textLines.contains("battery:    79% (charging)"))
    }

    @Test func modeSwitchSendsTheTabledByteAndWaitsForTheCamera() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        try await pocket.setMode(.photo)
        let frame = try #require(cam.commands.first { $0.cmdSet == 0x02 && $0.cmdId == 0xE1 })
        #expect(frame.payload == [0x17])
        #expect(frame.receiver == Duml.rxCamera)
        #expect(pocket.mode == .photo)

        let report = await pocket.modeReport()
        #expect(report.mode == .photo)
        #expect(report.label == "Photo")
        #expect(!report.available.contains(.livephoto))

        try await pocket.setMode(.slowmo)
        #expect(sent(cam, 0x02, 0xE1).last == [0x00])
    }

    @Test func modeSwitchToTheCurrentModeSendsNothing() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        try await pocket.setMode(.video)
        #expect(sent(cam, 0x02, 0xE1).isEmpty)
    }

    @Test func modeSwitchRefusesWhileRecording() async throws {
        let cam = try FakeCamera()
        cam.recording = true
        let pocket = try await connect(cam)
        defer { pocket.close() }
        await #expect(throws: PocketError.self) { try await pocket.setMode(.photo) }
        #expect(sent(cam, 0x02, 0xE1).isEmpty)
    }

    @Test func modeSwitchIsUnconfirmedWhenTheCameraIgnoresIt() async throws {
        let cam = try FakeCamera()
        cam.ignoresMode = true
        let pocket = try await connect(cam)
        defer { pocket.close() }
        await #expect(throws: PocketError.self) { try await pocket.setMode(.photo) }
    }

    @Test func livePhotoIsNeverSentAsANewMode() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        await #expect(throws: PocketError.self) { try await pocket.setMode(.livephoto) }
        #expect(sent(cam, 0x02, 0xE1).isEmpty)
    }

    @Test func photoSwitchesShootsAndRestoresTheMode() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        pocket.mediaStub = { [earlier, still] in cam.shutters > 0 ? [still, earlier] : [earlier] }
        let result = try await pocket.takePhoto()
        #expect(sent(cam, 0x02, 0xE1) == [[0x17], [0x01]])
        #expect(sent(cam, 0x02, 0x01) == [[0x01]])
        #expect(result.stills.map(\.name) == ["DJI_20260101120100_0002_D.JPG"])
        #expect(result.modeBefore == .video)
        #expect(result.modeAfter == .video)
        #expect(cam.mode == 0x01)

        let order = cam.commands.compactMap { f -> String? in
            switch (f.cmdSet, f.cmdId) {
            case (0x02, 0xE1): "mode \(f.payload)"
            case (0x02, 0x01): "shutter"
            default: nil
            }
        }
        #expect(order == ["mode [23]", "shutter", "mode [1]"])
    }

    @Test func photoWithKeepModeStaysInPhoto() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        pocket.mediaStub = { [earlier, still] in cam.shutters > 0 ? [still, earlier] : [earlier] }
        let result = try await pocket.takePhoto(keepMode: true)
        #expect(sent(cam, 0x02, 0xE1) == [[0x17]])
        #expect(result.modeAfter == .photo)
        #expect(cam.mode == 0x17)
    }

    @Test func photoInAPhotoModeDoesNotSwitch() async throws {
        let cam = try FakeCamera()
        cam.mode = 0x17
        let pocket = try await connect(cam)
        defer { pocket.close() }
        pocket.mediaStub = { [earlier, still] in cam.shutters > 0 ? [still, earlier] : [earlier] }
        _ = try await pocket.takePhoto()
        #expect(sent(cam, 0x02, 0xE1).isEmpty)
        #expect(cam.shutters == 1)
    }

    @Test func photoRestoresTheModeWhenTheShutterIsRefused() async throws {
        let cam = try FakeCamera()
        cam.refusesShutter = true
        let pocket = try await connect(cam)
        defer { pocket.close() }
        pocket.mediaStub = { [earlier] in [earlier] }
        await #expect(throws: PocketError.self) { try await pocket.takePhoto() }
        #expect(cam.shutters == 1)
        #expect(sent(cam, 0x02, 0xE1) == [[0x17], [0x01]])
        #expect(cam.mode == 0x01)
    }

    @Test func photoRefusesWhileRecording() async throws {
        let cam = try FakeCamera()
        cam.recording = true
        let pocket = try await connect(cam)
        defer { pocket.close() }
        await #expect(throws: PocketError.self) { try await pocket.takePhoto() }
        #expect(cam.shutters == 0)
        #expect(sent(cam, 0x02, 0xE1).isEmpty)
    }

    @Test func toggleStartsAnIdleCameraAndStopsARecordingOne() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        #expect(try await pocket.toggle() == .started)
        #expect(cam.recording)
        #expect(try await pocket.toggle() == .stopped)
        #expect(!cam.recording)
        #expect(sent(cam, 0x02, 0x02) == [[0x01], [0x00]])
    }

    @Test func toggleInAPhotoModeFiresTheShutter() async throws {
        let cam = try FakeCamera()
        cam.mode = 0x17
        let pocket = try await connect(cam)
        defer { pocket.close() }
        #expect(try await pocket.toggle() == .photo)
        #expect(cam.shutters == 1)
        #expect(sent(cam, 0x02, 0x02).isEmpty)
    }

    @Test func stopIsSentAgainUntilTheCameraStops() async throws {
        let cam = try FakeCamera()
        cam.recording = true
        cam.ignoredStops = 2
        let pocket = try await connect(cam)
        defer { pocket.close() }
        try await pocket.stopRecording()
        #expect(!cam.recording)
        #expect(sent(cam, 0x02, 0x02) == [[0x00], [0x00], [0x00]])
    }

    @Test func recenterSendsTheOfficialAppsButtonToTheGimbal() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        try await pocket.recenter()
        let frame = try #require(cam.commands.first { $0.cmdSet == 0x04 && $0.cmdId == 0x4C })
        #expect(frame.payload == [0xFE, 0x08])
        #expect(frame.receiver == 0x04)
    }

    @Test func gimbalModeCombinesTheAttitudeFamilyAndTiltLock() async throws {
        let cam = try FakeCamera()
        cam.tilt = 1
        let pocket = try await connect(cam)
        defer { pocket.close() }
        #expect(await pocket.gimbalMode(timeout: 2) == .tiltLocked)
        cam.tilt = 0
        #expect(await pocket.gimbalMode(timeout: 2) == .follow)
    }

    @Test func setGimbalModeSendsOpenCinesFramesAndReadsBack() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        try await pocket.setGimbalMode(.tiltLocked)
        #expect(sent(cam, 0x04, 0x4C) == [[0x02, 0x08]])
        #expect(sent(cam, 0x04, 0x50).contains([0x00, 0x04, 0x01, 0x01]))

        try await pocket.setGimbalMode(.fpv)
        #expect(sent(cam, 0x04, 0x4C).last == [0x01, 0x08])
        #expect(await pocket.gimbalMode(timeout: 2) == .fpv)

        try await pocket.setGimbalMode(.follow)
        #expect(cam.gimbalFamily == 2 && cam.tilt == 0)
    }

    @Test func controlResultsRoundTripAsJSON() throws {
        let report = ModeReport(mode: .video, label: "Video", available: PocketMode.offered(current: .video))
        #expect(try JSONDecoder().decode(ModeReport.self, from: JSONEncoder().encode(report)) == report)
        #expect(PocketMode.offered(current: .livephoto).contains(.livephoto))
        #expect(PocketGimbalMode(rawValue: "tilt-locked") == .tiltLocked)
    }
}

@MainActor
@Suite struct StopTests {
    @Test func stopWaitsForTheCameraToReportBeforeCallingItStopped() async throws {
        let cam = try FakeCamera()
        cam.recording = true
        cam.ignoredStops = 1
        let link = Datalink(host: FakeCamera.host, pairingToken: "osmo", port: cam.port, pokePort: nil)
        try await link.open(register: false)
        let pocket = Pocket(link: link, host: FakeCamera.host, model: nil)
        pocket.ackTimeout = 0.5
        pocket.confirmTimeout = 0.5
        pocket.stopTimeout = 3
        defer { pocket.close() }
        try await pocket.stopRecording()
        #expect(!cam.recording)
        #expect(pocket.snapshot.isRecording == false)
    }

    @Test func photoWhoseRestoreFailsStillReturnsTheShot() async throws {
        let cam = try FakeCamera()
        let link = Datalink(host: FakeCamera.host, pairingToken: "osmo", port: cam.port, pokePort: nil)
        try await link.open(register: false)
        let pocket = Pocket(link: link, host: FakeCamera.host, model: nil)
        pocket.ackTimeout = 0.5
        pocket.modeTimeout = 1
        pocket.stillTimeout = 2
        defer { pocket.close() }
        let earlier = MediaFile(path: "/DCIM/DJI_001/DJI_20260101120000_0001_D.MP4", thumbPath: "", handle: 0x101, storage: 1)
        let still = MediaFile(path: "/DCIM/DJI_001/DJI_20260101120100_0002_D.JPG", thumbPath: "", handle: 0x102, storage: 1)
        pocket.mediaStub = {
            if cam.shutters > 0 { cam.ignoresMode = true }
            return cam.shutters > 0 ? [still, earlier] : [earlier]
        }
        let result = try await pocket.takePhoto()
        #expect(result.stills.count == 1)
        #expect(result.modeBefore == .video)
        #expect(result.modeAfter == .photo)
        #expect(cam.shutters == 1)
    }
}
