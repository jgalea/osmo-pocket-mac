import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

@Suite struct DeleteGuardTests {
    let a = MediaFile(path: "/DCIM/DJI_001/DJI_20260101120000_0001_D.MP4", thumbPath: "", handle: 0x101, storage: 1)
    let b = MediaFile(path: "/DCIM/DJI_001/DJI_20260101120100_0002_D.MP4", thumbPath: "", handle: 0x102, storage: 1)

    @Test func exactNameResolvesThatClip() throws {
        let hit = try DeleteGuard.resolve(["DJI_20260101120100_0002_D.MP4"], in: [a, b])
        #expect(hit == [b])
    }

    @Test func nearMissNamesAreRefused() {
        for name in ["dji_20260101120100_0002_d.mp4", "DJI_20260101120100_0002_D", " DJI_20260101120100_0002_D.MP4",
                     "DJI_20260101120100_0002_D.MP4 ", "/DCIM/DJI_001/DJI_20260101120100_0002_D.MP4", "*.MP4", ""] {
            #expect(throws: PocketError.self) { try DeleteGuard.resolve([name], in: [a, b]) }
        }
    }

    @Test func zeroHandleIsRefused() {
        var unvouched = b
        unvouched.handle = 0
        unvouched.handleCandidate = 0x102
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([b.filename], in: [a, unvouched]) }
    }

    @Test func handleTheDecoderFlaggedSharedIsRefused() {
        var shared = b
        shared.handleShared = true
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([b.filename], in: [a, shared]) }
    }

    @Test func handleCollidingWithAnotherListedFileIsRefused() {
        var twin = a
        twin.handle = b.handle
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([b.filename], in: [twin, b]) }
    }

    @Test func sameNameOnBothStoragesIsRefused() {
        var onSD = b
        onSD.storage = 0
        onSD.handle = 0x202
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([b.filename], in: [b, onSD]) }
    }

    @Test func oneBadNameRefusesTheWholeBatch() {
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([a.filename, "DJI_missing.MP4"], in: [a, b]) }
    }

    @Test func emptyRequestIsRefused() {
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([], in: [a, b]) }
    }

    @Test func nonPrintableCameraNameCannotBeMatched() {
        let hostile = MediaFile(path: "/DCIM/x\u{1B}[2J.MP4", thumbPath: "", handle: 0x103, storage: 1)
        #expect(throws: PocketError.self) { try DeleteGuard.resolve([hostile.filename], in: [a, hostile]) }
    }

    @Test func deleteFrameCarriesTheGuardedHandle() throws {
        let file = try #require(try DeleteGuard.resolve([a.filename], in: [a, b]).first)
        let frame = Commands.deleteMedia(handle: file.handle, counter: 1)
        #expect(frame.cmdSet == 0x00 && frame.cmdId == 0x28)
        #expect(Array(frame.payload[1...4]) == [0x01, 0x01, 0x00, 0x00])
    }
}

@Suite(.serialized) struct DownloadTests {
    @Test func sizeMustMatchTheListing() throws {
        try MediaDownload.verifySize(1_000, expected: 1_000)
        #expect(throws: PocketError.self) { try MediaDownload.verifySize(999, expected: 1_000) }
        #expect(throws: PocketError.self) { try MediaDownload.verifySize(1_001, expected: 1_000) }
        #expect(throws: PocketError.self) { try MediaDownload.verifySize(0, expected: 0) }
    }

    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-dl-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func stubbed(_ routes: [String: (Int, Data)]) -> URLSessionConfiguration {
        StubHTTP.routes = routes
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubHTTP.self]
        return config
    }

    func url(_ storage: Int) -> URL {
        URL(string: "http://camera.example/v2?storage=\(storage)&path=/DCIM/DJI_001/DJI_0001.MP4")!
    }

    @Test func matchingBodyLandsAtomicallyAndFallsBackPastA404() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Data((0..<5_000).map { UInt8($0 % 251) })
        let config = stubbed([url(1).absoluteString: (404, Data()), url(0).absoluteString: (200, body)])
        let target = dir.appendingPathComponent("DJI_0001.MP4")
        let seen = Counter()
        try await MediaDownload.fetch([url(1), url(0)], expected: 5_000, to: target, configuration: config) { got, _ in
            seen.set(got)
        }
        #expect(try Data(contentsOf: target) == body)
        #expect(seen.value == 5_000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["DJI_0001.MP4"])

        await #expect(throws: PocketError.self) {
            try await MediaDownload.fetch([url(0)], expected: 5_000, to: target, configuration: config)
        }
    }

    @Test func wrongSizeLeavesNothingBehind() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("DJI_0001.MP4")
        for size in [4_999, 5_001] {
            let config = stubbed([url(0).absoluteString: (200, Data(count: size))])
            await #expect(throws: PocketError.self) {
                try await MediaDownload.fetch([url(0)], expected: 5_000, to: target, configuration: config)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UInt64 = 0
    var value: UInt64 { lock.withLock { stored } }
    func set(_ v: UInt64) { lock.withLock { stored = v } }
}

final class StubHTTP: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: (Int, Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body) = Self.routes[request.url?.absoluteString ?? ""] ?? (404, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "\(body.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            let mid = body.count / 2
            client?.urlProtocol(self, didLoad: body.prefix(mid))
            client?.urlProtocol(self, didLoad: body.suffix(from: mid))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
