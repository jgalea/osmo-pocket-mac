import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

@MainActor
@Suite struct PocketTests {
    func connect(_ cam: FakeCamera) async throws -> Pocket {
        let link = Datalink(host: "127.0.0.1", pairingToken: "osmo", port: cam.port, pokePort: nil)
        try await link.open(register: false)
        let pocket = Pocket(link: link, host: "127.0.0.1", model: nil)
        pocket.ackTimeout = 0.5
        pocket.confirmTimeout = 0.5
        return pocket
    }

    @Test func statusSnapshotReportsStorageAndRecordingState() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        let s = await pocket.status(timeout: 2)
        #expect(s.storageTotalMB == 122_000)
        #expect(s.storageFreeMB == 100_000)
        #expect(s.isRecording == false)
        #expect(s.batteryPercent == nil)
        #expect(s.textLines.contains("storage:    100000 / 122000 MB free"))

        let json = try JSONEncoder().encode(s)
        #expect(try JSONDecoder().decode(CameraSnapshot.self, from: json) == s)
    }

    @Test func startAndStopRecordingFollowTheCamera() async throws {
        let cam = try FakeCamera()
        let pocket = try await connect(cam)
        defer { pocket.close() }
        try await pocket.startRecording()
        #expect(pocket.snapshot.isRecording == true)
        #expect(cam.recording)
        try await pocket.stopRecording()
        #expect(pocket.snapshot.isRecording == false)
        #expect(!cam.recording)
    }

    @Test func startRefusesAnAlreadyRecordingCameraWithoutTouchingIt() async throws {
        let cam = try FakeCamera()
        cam.recording = true
        let pocket = try await connect(cam)
        defer { pocket.close() }
        await #expect(throws: PocketError.self) { try await pocket.startRecording() }
        #expect(!cam.commands.contains { $0.cmdSet == 0x02 && $0.cmdId == 0x02 })
    }

    @Test func startReportsUnconfirmedWhenTheCameraIgnoresIt() async throws {
        let cam = try FakeCamera()
        cam.ignoresRecord = true
        let pocket = try await connect(cam)
        defer { pocket.close() }
        await #expect(throws: PocketError.self) { try await pocket.startRecording() }
    }

    @Test func cachedAddressConnectsOnlyToTheSameCamera() async throws {
        let cam = try FakeCamera()
        let known = StationCache(host: "127.0.0.1", identity: cam.identity, modelId: nil)
        let pocket = try #require(await Pocket.openCached(known, port: cam.port, pokePort: nil))
        #expect(pocket.host == "127.0.0.1")
        pocket.close()

        let other = StationCache(host: "127.0.0.1", identity: [0, 4, 0, 0x4F, 0x54, 0x48, 0x52], modelId: nil)
        #expect(await Pocket.openCached(other, port: cam.port, pokePort: nil) == nil)
    }

    @Test func cachedAddressThatDoesNotAnswerFallsThrough() async throws {
        let cam = try FakeCamera()
        cam.answersHandshake = false
        let cache = StationCache(host: "127.0.0.1", identity: cam.identity, modelId: nil)
        #expect(await Pocket.openCached(cache, port: cam.port, pokePort: nil) == nil)
    }
}

@Suite struct ModelTests {
    @Test func sanitizeStripsEscapesAndControlCharacters() {
        let hostile = "Pocket\u{1B}[2J\u{07}\nname\u{202E}"
        let clean = Sanitize.text(hostile)
        #expect(clean == "Pocket?[2J??name?")
        #expect(!clean.unicodeScalars.contains { $0.value < 0x20 || $0.value > 0x7E })
    }

    @Test func sanitizeBoundsLength() {
        #expect(Sanitize.text(String(repeating: "a", count: 500), limit: 64).count == 64)
    }

    @Test func clipMapsStorageKindAndSanitizesPath() {
        let video = Clip(MediaFile(path: "/DCIM/100MEDIA/DJI_0001.MP4", thumbPath: "", sizeBytes: 3 * 1_048_576,
                                   durationSeconds: 7, storage: 1))
        #expect(video.store == .internalStorage)
        #expect(video.isVideo)
        #expect(video.name == "DJI_0001.MP4")
        #expect(video.textLine == "/DCIM/100MEDIA/DJI_0001.MP4\t7s\t3 MB\tinternal")

        let photo = Clip(MediaFile(path: "/DCIM/x\u{1B}[31m.JPG", thumbPath: "", storage: 0))
        #expect(photo.store == .sd)
        #expect(!photo.isVideo)
        #expect(!photo.path.contains("\u{1B}"))
    }

    @Test func staleOrCorruptCacheFileIsIgnored() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-cache-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(StationCache.load(from: url) == nil)
        try Data("{not json".utf8).write(to: url)
        #expect(StationCache.load(from: url) == nil)
    }
}
