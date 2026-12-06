import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

@Suite struct AccessPointTests {
    let apSecret = "wpa2-secret9"

    func reply(_ text: String, status: UInt8 = 0) -> [UInt8] {
        [status, UInt8(text.utf8.count)] + Array(text.utf8)
    }

    @Test func parsesStatusStringReplies() throws {
        let ap = try CameraAccessPoint.parse(
            ssidReply: reply("OsmoPocket4-1A2B"), passwordReply: reply(apSecret), homeSSID: "Home")
        #expect(ap.ssid == "OsmoPocket4-1A2B")
        #expect(ap.password == apSecret)
        #expect(!ap.description.contains(apSecret))
        #expect(!"\(ap)".contains(apSecret))
    }

    @Test func refusalsAndBadValuesThrow() {
        let cases: [([UInt8], [UInt8])] = [
            ([0xE4], reply(apSecret)),
            (reply("OsmoPocket4-1A2B"), [0xE0]),
            (reply("OsmoPocket4-1A2B"), [0xE4, 0]),
            ([0, 0], reply(apSecret)),
            (reply("OsmoPocket4-1A2B"), reply("short")),
            (reply("OsmoPocket4-1A2B"), reply(String(repeating: "x", count: 64))),
            (reply("Home"), reply(apSecret)),
            (reply("CoffeeShop"), reply(apSecret)),
        ]
        for (ssid, password) in cases {
            #expect(throws: PocketError.self) {
                try CameraAccessPoint.parse(ssidReply: ssid, passwordReply: password, homeSSID: "Home")
            }
        }
    }

    final class Script {
        var sent: [String] = []
        var role: [UInt8] = [0, 1]
        var ssid: [UInt8] = []
        var password: [UInt8] = []
        var silentSSIDReads = 0

        func exchange(_ f: Duml.Frame) throws -> Duml.Frame {
            let key = String(format: "%02x/%02x", f.cmdSet, f.cmdId)
            sent.append(key)
            let payload: [UInt8]
            switch key {
            case "07/39": payload = role
            case "07/48": payload = [0]
            case "53/10": throw PocketError.timeout("53/10")
            case "07/07":
                if silentSSIDReads > 0 { silentSSIDReads -= 1; throw PocketError.timeout("07/07") }
                payload = ssid
            case "07/0e": payload = password
            default: throw PocketError.timeout(key)
            }
            return Duml.Frame(sender: f.receiver, receiver: f.sender, seq: f.seq, flags: Duml.flagResponse,
                              cmdSet: f.cmdSet, cmdId: f.cmdId, payload: payload)
        }
    }

    @MainActor
    func read(_ script: Script, logged: inout [String]) async throws -> CameraAccessPoint {
        var lines: [String] = []
        defer { logged = lines }
        var seq: UInt16 = 0
        return try await AccessPointRead.run(
            homeSSID: "Home", exchange: { f, _ in try script.exchange(f) },
            next: { seq += 1; return seq }, sleep: { _ in }, log: { lines.append($0) })
    }

    @MainActor
    @Test func stationCameraIsSwitchedBackBeforeTheCredentialsAreRead() async throws {
        let script = Script()
        script.ssid = reply("OsmoPocket4-1A2B")
        script.password = reply(apSecret)
        script.silentSSIDReads = 1
        var logged: [String] = []
        let ap = try await read(script, logged: &logged)
        #expect(ap.ssid == "OsmoPocket4-1A2B")
        #expect(script.sent == ["07/39", "07/48", "53/10", "07/07", "07/07", "07/0e"])
        #expect(!logged.isEmpty)
        #expect(!logged.contains { $0.contains(apSecret) })
    }

    @MainActor
    @Test func cameraAlreadyOnItsAccessPointIsLeftAlone() async throws {
        let script = Script()
        script.role = [0, 0]
        script.ssid = reply("OsmoPocket4-1A2B")
        script.password = reply(apSecret)
        var logged: [String] = []
        _ = try await read(script, logged: &logged)
        #expect(!script.sent.contains("07/48"))
    }

    @MainActor
    @Test func refusedPasswordStopsTheDownload() async throws {
        let script = Script()
        script.ssid = reply("OsmoPocket4-1A2B")
        script.password = [0xE4]
        var logged: [String] = []
        await #expect(throws: PocketError.self) { try await read(script, logged: &logged) }
    }
}

@Suite struct MediaSelectionTests {
    let internalClip = MediaFile(path: "/DCIM/DJI_001/DJI_20261206170923_0004_D.MP4", thumbPath: "",
                                 handle: 0x4000_0104, sizeBytes: 5_000, storage: 1)
    let older = MediaFile(path: "/DCIM/DJI_001/DJI_20261205125911_0003_D.MP4", thumbPath: "",
                          handle: 0x4000_0103, sizeBytes: 4_000, storage: 1)
    let hidden = MediaFile(path: "/DCIM/DJI_001/.DJI_20261206170923_0005_D.MP4", thumbPath: "", storage: 1)
    let hostile = MediaFile(path: "/DCIM/DJI_001/DJI_20261206\u{1B}[2J.MP4", thumbPath: "", storage: 1)

    var files: [MediaFile] { [internalClip, older, hidden, hostile] }

    var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    @Test func todayMatchesTheDateStampInTheName() throws {
        let now = try #require(utc.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 18)))
        #expect(try MediaDownload.select(.today, in: files, now: now, calendar: utc) == [internalClip])
        let next = try #require(utc.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 1)))
        #expect(try MediaDownload.select(.today, in: files, now: next, calendar: utc).isEmpty)
    }

    @Test func allLeavesOutUnsafeNames() throws {
        #expect(try MediaDownload.select(.all, in: files) == [internalClip, older])
    }

    @Test func namesMustMatchExactly() throws {
        #expect(try MediaDownload.select(.names([older.filename]), in: files) == [older])
        #expect(throws: PocketError.self) { try MediaDownload.select(.names(["DJI_0003.MP4"]), in: files) }
    }

    @MainActor
    @Test func urlsTryTheListedStorageFirstOnTheCameraAccessPoint() throws {
        let urls = MediaDownload.urls(for: internalClip, model: nil)
        #expect(urls.count == 2)
        let parts = try urls.map { try #require(URLComponents(url: $0, resolvingAgainstBaseURL: false)) }
        #expect(parts.allSatisfy { $0.scheme == "http" && $0.host == CameraSoftAP.host && $0.path == "/v2" })
        #expect(parts.map { $0.queryItems?.first { $0.name == "storage" }?.value } == ["1", "0"])
        #expect(parts.allSatisfy { $0.queryItems?.first { $0.name == "path" }?.value == internalClip.path })

        let sd = MediaFile(path: internalClip.path, thumbPath: "", handle: 0x104, storage: 0)
        let sdParts = MediaDownload.urls(for: sd, model: nil).compactMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        #expect(sdParts.map { $0.queryItems?.first { $0.name == "storage" }?.value } == ["0", "1"])

        let pocket3 = CameraModel.resolve(modelId: 0x20, name: nil)
        let p3 = MediaDownload.urls(for: internalClip, model: pocket3)
            .compactMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        #expect(p3.first?.queryItems?.first { $0.name == "storage" }?.value == "0")
    }
}

@Suite(.serialized) struct DownloadTests {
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

    func url(_ storage: Int, _ name: String = "DJI_0001.MP4") -> URL {
        MediaHTTP.pathURL(storage: storage, path: "/DCIM/DJI_001/\(name)")!
    }

    func body(_ size: Int) -> Data { Data((0..<size).map { UInt8($0 % 251) }) }

    @Test func sizeMustMatchTheListing() throws {
        try MediaDownload.verifySize(1_000, expected: 1_000)
        #expect(throws: PocketError.self) { try MediaDownload.verifySize(999, expected: 1_000) }
        #expect(throws: PocketError.self) { try MediaDownload.verifySize(1_001, expected: 1_000) }
        #expect(throws: PocketError.self) { try MediaDownload.verifySize(0, expected: 0) }
    }

    @Test func matchingBodyLandsAtomicallyAndFallsBackPastA404() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = stubbed([url(1).absoluteString: (404, Data()), url(0).absoluteString: (200, body(5_000))])
        let target = dir.appendingPathComponent("DJI_0001.MP4")
        let seen = Counter()
        try await MediaDownload.fetch([url(1), url(0)], expected: 5_000, to: target, configuration: config) { got, _ in
            seen.set(got)
        }
        #expect(try Data(contentsOf: target) == body(5_000))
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

    @Test func localStateComparesTheSizeOnDisk() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("DJI_0001.MP4")
        #expect(MediaDownload.localState(of: target, expected: 10) == .missing)
        try body(10).write(to: target)
        #expect(MediaDownload.localState(of: target, expected: 10) == .complete)
        #expect(MediaDownload.localState(of: target, expected: 11) == .different(10))
        #expect(MediaDownload.localState(of: target, expected: 0) == .different(10))
    }

    @MainActor
    @Test func rerunSkipsFinishedFilesKeepsMismatchesAndCarriesOnPastAFailure() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = ["DJI_0001.MP4", "DJI_0002.MP4", "DJI_0003.MP4", "DJI_0004.MP4"]
        let files = names.map { MediaFile(path: "/DCIM/DJI_001/\($0)", thumbPath: "", handle: 0x101, sizeBytes: 3_000, storage: 0) }
        try body(3_000).write(to: dir.appendingPathComponent(names[0]))
        try Data(count: 1_200).write(to: dir.appendingPathComponent(names[1]))
        let config = stubbed([
            url(0, names[2]).absoluteString: (200, Data(count: 2_999)),
            url(0, names[3]).absoluteString: (200, body(3_000)),
        ])
        let results = try await MediaDownload.run(files, to: dir, model: nil, configuration: config)
        #expect(results.map(\.status) == [.skipped, .failed, .failed, .downloaded])
        #expect(results.map(\.name) == names)
        #expect(results[1].error?.contains("1200 bytes") == true)
        #expect(try Data(contentsOf: dir.appendingPathComponent(names[1])).count == 1_200)
        #expect(try Data(contentsOf: dir.appendingPathComponent(names[3])) == body(3_000))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == [names[0], names[1], names[3]])
    }

    @MainActor
    @Test func cancellationStopsTheBatch() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = [MediaFile(path: "/DCIM/DJI_001/DJI_0001.MP4", thumbPath: "", sizeBytes: 10, storage: 0)]
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MediaDownload.run(files, to: dir, model: nil, configuration: stubbed([:]))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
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
