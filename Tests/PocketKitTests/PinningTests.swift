import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

@Suite struct PinningTests {
    let a = Candidate(id: UUID(), name: "OsmoPocket4-AAAA", verified: true)
    let b = Candidate(id: UUID(), name: "OsmoPocket4-BBBB", verified: true)
    let spoof = Candidate(id: UUID(), name: "Osmo Pocket", verified: false)

    @Test func pinnedCameraIsAcceptedWithoutAskingAgain() throws {
        let choice = try CameraPin.choose([b, a], pinned: a.id, nameFilter: "pocket")
        #expect(choice == CameraPin.Choice(id: a.id, needsPin: false))
    }

    @Test func differentIdentifierIsRejectedWhenAPinExists() {
        #expect(throws: PocketError.self) {
            try CameraPin.choose([b], pinned: a.id, nameFilter: "pocket")
        }
        #expect(throws: PocketError.self) {
            try CameraPin.choose([spoof], pinned: spoof.id, nameFilter: "pocket")
        }
    }

    @Test func severalVerifiedCamerasWithoutAPinAreRefused() {
        #expect(throws: PocketError.self) {
            try CameraPin.choose([a, b], pinned: nil, nameFilter: "pocket")
        }
    }

    @Test func nameFilterNarrowsSeveralCamerasToOneNeedingConfirmation() throws {
        let choice = try CameraPin.choose([a, b], pinned: nil, nameFilter: "BBBB")
        #expect(choice == CameraPin.Choice(id: b.id, needsPin: true))
    }

    @Test func unverifiedNameMatchIsNeverChosen() {
        #expect(throws: PocketError.self) {
            try CameraPin.choose([spoof], pinned: nil, nameFilter: "pocket")
        }
        #expect(throws: PocketError.self) {
            try CameraPin.choose([spoof, a, b], pinned: nil, nameFilter: "pocket")
        }
    }

    @Test func unverifiedDeviceDoesNotCountAsASecondCamera() throws {
        let choice = try CameraPin.choose([spoof, a], pinned: nil, nameFilter: "pocket")
        #expect(choice.id == a.id)
    }
}

@Suite struct StationCacheFileTests {
    func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func mode(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.posixPermissions] as? Int ?? -1) & 0o777
    }

    @Test func newCacheIsPrivateToTheUser() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("pocket/station.json")
        try StationCache(host: "camera.example", identity: [1, 2, 3]).save(to: url)
        #expect(try mode(url.deletingLastPathComponent()) == 0o700)
        #expect(try mode(url) == 0o600)
    }

    @Test func existingLooseCacheIsTightenedOnWrite() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("pocket")
        let url = dir.appendingPathComponent("station.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try StationCache(host: "camera.example", identity: [1]).save(to: url)
        #expect(try mode(dir) == 0o700)
        #expect(try mode(url) == 0o600)
    }

    @Test func pinSurvivesSaveAndLoadAndOldFilesLoadWithoutOne() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("station.json")
        let id = UUID().uuidString
        try StationCache(host: "camera.example", identity: [1], modelId: 7, peripheralId: id).save(to: url)
        #expect(StationCache.load(from: url)?.peripheralId == id)

        let old = #"{"host":"camera.example","identityHash":"ab"}"#
        try Data(old.utf8).write(to: url)
        let loaded = try #require(StationCache.load(from: url))
        #expect(loaded.peripheralId == nil)
    }

    @Test @MainActor func forgetRemovesThePin() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("station.json")
        try StationCache(host: "camera.example", identity: [1], peripheralId: UUID().uuidString).save(to: url)
        Pocket.forgetWiFi(cacheURL: url)
        #expect(StationCache.load(from: url) == nil)
    }
}

@Suite struct MediaListCapTests {
    func chunk(counter: UInt8, bytes: Int) -> Duml.Frame {
        var payload: [UInt8] = [0x4A, 0x01, 0, 0, counter, 0, 0, 0, 0, 0]
        payload += [UInt8](repeating: 0x41, count: bytes)
        return Duml.Frame(sender: 1, receiver: 2, seq: 1, flags: Duml.flagNotify, cmdSet: 0x00, cmdId: 0x27, payload: payload)
    }

    @Test func chunksUnderTheCapAreKept() {
        var b = BoundedAssembler(limit: 100)
        let first = b.ingest(chunk(counter: 1, bytes: 60))
        #expect(first)
        let second = b.ingest(chunk(counter: 1, bytes: 40))
        #expect(second)
        #expect(!b.exceeded)
        #expect(b.assembler.assembled(counter: 1).count == 100)
    }

    @Test func chunksPastTheCapAreDroppedAndFlagged() {
        var b = BoundedAssembler(limit: 100)
        let first = b.ingest(chunk(counter: 1, bytes: 60))
        #expect(first)
        let over = b.ingest(chunk(counter: 1, bytes: 41))
        #expect(!over)
        #expect(b.exceeded)
        let after = b.ingest(chunk(counter: 1, bytes: 1))
        #expect(!after)
        #expect(b.assembler.assembled(counter: 1).count == 60)
    }
}
