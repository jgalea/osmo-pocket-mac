import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

@MainActor
@Suite struct DatalinkTests {
    @Test func handshakeRegisterStatusAndRecord() async throws {
        let cam = try FakeCamera()
        let link = Datalink(host: "127.0.0.1", pairingToken: "osmo", port: cam.port, pokePort: nil)
        var status = CameraStatus()
        link.onFrame = { CameraStatusDecoder.apply($0, to: &status) }
        try await link.open(register: false)
        #expect(link.handshakeAcked)

        let id = try await link.request(Commands.getWifiSsid(id: 0), timeout: 2, label: "identity")
        #expect(id.payload == cam.identity)

        link.completeRegistration()
        try await Task.sleep(for: .milliseconds(300))
        let subs = cam.commands.filter { $0.cmdSet == 0x00 && $0.cmdId == 0x99 }
        #expect(subs.count == Commands.subscriptionKeys.count)
        #expect(cam.acks > 0)
        #expect(status.recordingReported)
        #expect(status.storageTotalMb == 122_000)
        #expect(status.storageFreeMb == 100_000)
        #expect(!status.isRecording)

        let ack = try await link.request(Commands.recordStart(seq: 0), timeout: 2, label: "start")
        #expect(ack.payload == [0])
        try await Task.sleep(for: .milliseconds(100))
        #expect(status.isRecording)
        _ = try await link.request(Commands.recordStop(seq: 0), timeout: 2, label: "stop")
        try await Task.sleep(for: .milliseconds(100))
        #expect(!status.isRecording)

        // Commands after the handshake carry the camera's window + 8 as their transport seq.
        let first = cam.commands.first
        #expect(first?.cmdSet == 0x07)
        link.close()
    }

    @Test func silentCameraFailsHandshake() async throws {
        let cam = try FakeCamera()
        cam.answersHandshake = false
        let link = Datalink(host: "127.0.0.1", pairingToken: "osmo", port: cam.port, pokePort: nil)
        await #expect(throws: DatalinkError.self) { try await link.open(register: false) }
        #expect(!link.handshakeAcked)
        link.close()
    }

    @Test func requestTimesOutWithoutReply() async throws {
        let cam = try FakeCamera()
        let link = Datalink(host: "127.0.0.1", pairingToken: "osmo", port: cam.port, pokePort: nil)
        try await link.open(register: false)
        // 02/8E has no fake reply: the waiter must time out, not match some other frame.
        await #expect(throws: DatalinkError.self) {
            _ = try await link.request(Commands.getSelfieFlip(), timeout: 0.3, label: "flip")
        }
        link.close()
    }
}

@Suite struct HelperTests {
    @Test func parsesQuotedAndHexAccounts() {
        let quoted = """
        keychain: "/path/to/login.keychain-db"
        class: "genp"
        attributes:
            "acct"<blob>="Home Net"
            "svce"<blob>="pocket-home-wifi"
        """
        #expect(HomeWiFi.parseAccount(quoted) == "Home Net")
        let hex = "    \"acct\"<blob>=0x436166C3A9  \"Caf\\303\\251\"\n"
        #expect(HomeWiFi.parseAccount(hex) == "Café")
        #expect(HomeWiFi.parseAccount("    \"svce\"<blob>=\"x\"") == nil)
    }

    @Test func redactsCredentials() throws {
        let w = try HomeWiFi(ssid: "Zanzibar", password: "correct horse")
        #expect(!w.description.contains("Zanzibar"))
        #expect(!w.description.contains("horse"))
        #expect(throws: HomeWiFi.Failure.self) { try HomeWiFi(ssid: "", password: "correct horse") }
        #expect(throws: HomeWiFi.Failure.self) { try HomeWiFi(ssid: "Zanzibar", password: "") }
        #expect(throws: HomeWiFi.Failure.self) { try HomeWiFi(ssid: "Zanzibar", password: "short") }
        #expect(throws: HomeWiFi.Failure.self) { try HomeWiFi(ssid: String(repeating: "a", count: 33), password: "correct horse") }
    }

    @Test func cacheVerifiesIdentityByHash() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pocket-cache-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let id: [UInt8] = [0, 3, 0, 0x41, 0x42, 0x43]
        try StationCache(host: "camera.example", identity: id, modelId: 0x2A).save(to: url)
        let loaded = try #require(StationCache.load(from: url))
        #expect(loaded.host == "camera.example")
        #expect(loaded.modelId == 0x2A)
        #expect(loaded.matches(id))
        #expect(!loaded.matches([0, 3, 0, 0x41, 0x42, 0x44]))
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(!raw.contains("ABC"))
    }

    @Test func primaryInterfaceIsLanIPv4() throws {
        let iface = try #require(LanSweep.primaryInterface())
        #expect(iface.name.hasPrefix("en"))
        #expect(!iface.address.hasPrefix("169.254."))
        #expect(MulticamDiscovery.hosts(address: iface.address, mask: iface.netmask) != nil)
    }

    @Test func probeSeesOnlyListeningPorts() async throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(fd, 4)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &len) }
        }
        let port = UInt16(bigEndian: addr.sin_port)
        #expect(await LanSweep.probe("127.0.0.1", port: port))
        close(fd)
        #expect(!(await LanSweep.probe("127.0.0.1", port: port)))
    }
}
