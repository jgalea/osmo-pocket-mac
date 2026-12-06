import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

/// A Wi-Fi interface that follows scripted joins. The camera address comes from its own subnet;
/// the home address only has to be something else.
@MainActor
final class FakeWiFi: WiFiNetwork {
    static let homeAddress = "home.example"
    static let cameraAddress = String(CameraSoftAP.host.dropLast()) + "23"

    var ssid: String?
    var addresses: [String]
    var hidesName = false
    var joins: [String] = []
    var passwordsSeen: [String] = []
    var disassociated = false
    /// The networks a join actually lands on; others throw `notVisible`.
    var reachable: Set<String>
    var cameraGivesAddress = true
    var homeNeverReturns = false
    var disassociateReturnsHome = false
    /// DHCP on the home network takes this long after a join.
    var homeAddressDelay: Duration = .zero

    init(home: String, camera: String) {
        ssid = home
        addresses = [Self.homeAddress]
        reachable = [home, camera]
    }

    func currentSSID() -> String? { hidesName ? nil : ssid }
    func ipv4Addresses() -> [String] { addresses }

    func join(ssid target: String, password: String) async throws {
        joins.append(target)
        passwordsSeen.append(password)
        guard reachable.contains(target) else { throw WiFiJoinError.notVisible }
        ssid = target
        if CameraSoftAP.isOsmoSoftAPSSID(target) {
            addresses = cameraGivesAddress ? [Self.cameraAddress] : []
        } else if !homeNeverReturns {
            addresses = []
            let delay = homeAddressDelay
            Task { @MainActor in
                try? await Task.sleep(for: delay)
                self.addresses = [Self.homeAddress]
            }
        }
    }

    func disassociate() {
        disassociated = true
        ssid = nil
        addresses = []
        if disassociateReturnsHome {
            ssid = "Home"
            addresses = [Self.homeAddress]
        }
    }
}

@MainActor
@Suite struct WiFiSwitchTests {
    let home = try! HomeWiFi(ssid: "Home", password: "home-phrase1")
    let camera = CameraAccessPoint(ssid: "OsmoPocket4-1A2B", password: "cam-phrase12")

    func switcher(_ wifi: FakeWiFi, lines: Lines = Lines()) -> WiFiSwitch {
        WiFiSwitch(network: wifi, home: home, joinTimeout: 0.3, joinRetryPause: 0.05, addressTimeout: 0.3,
                   poll: 0.02, rejoinAttempts: 2, log: { lines.add($0) }, notice: { lines.add($0) })
    }

    final class Lines {
        var all: [String] = []
        func add(_ s: String) { all.append(s) }
    }

    @Test func bodyRunsOnTheCameraNetworkAndTheMacRejoinsHome() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        let lines = Lines()
        let (value, restored) = try await switcher(wifi, lines: lines).run(camera: camera) {
            #expect(wifi.addresses == [FakeWiFi.cameraAddress])
            return 42
        }
        #expect(value == 42)
        #expect(restored)
        #expect(wifi.joins == [camera.ssid, "Home"])
        #expect(wifi.ssid == "Home")
        #expect(!lines.all.isEmpty)
        #expect(!lines.all.contains { $0.contains(camera.password) || $0.contains(home.password) })
    }

    @Test func failedBodyStillRejoinsHomeAndRethrows() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        await #expect(throws: PocketError.self) {
            _ = try await switcher(wifi).run(camera: camera) { () async throws -> Int in
                throw PocketError.downloadStatus(500)
            }
        }
        #expect(wifi.joins == [camera.ssid, "Home"])
        #expect(wifi.addresses == [FakeWiFi.homeAddress])
    }

    @Test func cancellationStillRejoinsHome() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        wifi.homeAddressDelay = .milliseconds(60)
        let s = switcher(wifi)
        let task = Task { @MainActor in
            try await s.run(camera: camera) { () async throws -> Int in
                try await Task.sleep(for: .seconds(30))
                return 1
            }
        }
        while wifi.joins.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(wifi.joins == [camera.ssid, "Home"])
        #expect(wifi.ssid == "Home")
        #expect(wifi.addresses == [FakeWiFi.homeAddress])
        #expect(!wifi.disassociated)
    }

    @Test func cameraNetworkOutOfRangeNeverLeavesHome() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        wifi.reachable = ["Home"]
        var ran = false
        await #expect(throws: PocketError.self) {
            _ = try await switcher(wifi).run(camera: camera) { ran = true }
        }
        #expect(!ran)
        #expect(wifi.joins.allSatisfy { $0 == camera.ssid })
        #expect(wifi.joins.count >= 2)
        #expect(wifi.ssid == "Home")
    }

    @Test func noCameraAddressRejoinsHome() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        wifi.cameraGivesAddress = false
        var ran = false
        await #expect(throws: PocketError.self) {
            _ = try await switcher(wifi).run(camera: camera) { ran = true }
        }
        #expect(!ran)
        #expect(wifi.joins == [camera.ssid, "Home"])
    }

    @Test func homeThatNeverComesBackFallsBackToDisassociateAndReportsIt() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        wifi.homeNeverReturns = true
        let lines = Lines()
        let (_, restored) = try await switcher(wifi, lines: lines).run(camera: camera) { 0 }
        #expect(!restored)
        #expect(wifi.joins == [camera.ssid, "Home", "Home"])
        #expect(wifi.disassociated)
        #expect(lines.all.contains { $0.contains("could not rejoin") })
    }

    @Test func disassociateThatLetsMacOSRejoinCountsAsRestored() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        wifi.homeNeverReturns = true
        wifi.disassociateReturnsHome = true
        let (_, restored) = try await switcher(wifi).run(camera: camera) { 0 }
        #expect(restored)
        #expect(wifi.disassociated)
    }

    @Test func hiddenNetworkNamesStillRejoinByAddress() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        wifi.hidesName = true
        let s = switcher(wifi)
        try s.preflight()
        let (_, restored) = try await s.run(camera: camera) { 0 }
        #expect(restored)
        #expect(wifi.joins == [camera.ssid, "Home"])
    }

    @Test func preflightRefusesAnythingButTheHomeNetwork() throws {
        let other = FakeWiFi(home: "Cafe", camera: camera.ssid)
        #expect(throws: PocketError.self) { try switcher(other).preflight() }

        let onCamera = FakeWiFi(home: "Home", camera: camera.ssid)
        onCamera.hidesName = true
        onCamera.addresses = [FakeWiFi.cameraAddress]
        #expect(throws: PocketError.self) { try switcher(onCamera).preflight() }

        let offline = FakeWiFi(home: "Home", camera: camera.ssid)
        offline.addresses = []
        #expect(throws: PocketError.self) { try switcher(offline).preflight() }

        try switcher(FakeWiFi(home: "Home", camera: camera.ssid)).preflight()
    }

    @Test func passwordsGoOnlyToTheirOwnNetworks() async throws {
        let wifi = FakeWiFi(home: "Home", camera: camera.ssid)
        _ = try await switcher(wifi).run(camera: camera) { 0 }
        #expect(wifi.passwordsSeen == [camera.password, home.password])
    }
}
