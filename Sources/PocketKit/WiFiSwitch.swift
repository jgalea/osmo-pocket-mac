import CoreWLAN
import Darwin
import Foundation
import OpenCineDJI

/// The Mac's Wi-Fi as the download sees it. `SystemWiFi` is the real one; tests pass a fake.
@MainActor
public protocol WiFiNetwork: AnyObject {
    /// The joined network's name, or nil when macOS hides it (no Location Services access) or
    /// the Mac is not joined.
    func currentSSID() -> String?
    func ipv4Addresses() -> [String]
    /// Joins `ssid`. The password is handed to the system API only.
    func join(ssid: String, password: String) async throws
    /// Leaves the current network, so macOS rejoins a known one on its own.
    func disassociate()
}

public enum WiFiJoinError: Error, CustomStringConvertible {
    case noInterface
    case poweredOff
    case notVisible
    case namesHidden
    case notSecured
    case failed(String)

    public var description: String {
        switch self {
        case .noInterface: "no Wi-Fi interface"
        case .poweredOff: "Wi-Fi is off"
        case .notVisible: "network not in range"
        case .namesHidden:
            "macOS hides Wi-Fi network names from this process; allow Location Services for the app running pocket (System Settings > Privacy & Security > Location Services)"
        case .notSecured: "network found, but only without WPA2/WPA3 personal security; not joining it"
        case .failed(let s): s
        }
    }
}

/// The Mac's Wi-Fi interface through CoreWLAN. Scans and joins run off the main thread.
@MainActor
public final class SystemWiFi: WiFiNetwork {
    public let interfaceName: String

    public init() throws {
        guard let iface = CWWiFiClient.shared().interface(), let name = iface.interfaceName else {
            throw WiFiJoinError.noInterface
        }
        guard iface.powerOn() else { throw WiFiJoinError.poweredOff }
        interfaceName = name
    }

    private var interface: CWInterface? { CWWiFiClient.shared().interface(withName: interfaceName) }

    public func currentSSID() -> String? { interface?.ssid() }

    public func ipv4Addresses() -> [String] { LanSweep.ipv4Addresses(interface: interfaceName) }

    public func join(ssid: String, password: String) async throws {
        let name = interfaceName
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard let iface = CWWiFiClient.shared().interface(withName: name) else {
                        throw WiFiJoinError.noInterface
                    }
                    let found = try iface.scanForNetworks(withName: ssid)
                    let secured = found.filter {
                        $0.supportsSecurity(.wpa2Personal) || $0.supportsSecurity(.wpa3Personal)
                            || $0.supportsSecurity(.wpa3Transition)
                    }
                    guard let best = secured.max(by: { $0.rssiValue < $1.rssiValue }) else {
                        if !found.isEmpty { throw WiFiJoinError.notSecured }
                        let all = (try? iface.scanForNetworks(withName: nil)) ?? []
                        throw !all.isEmpty && all.allSatisfy({ $0.ssid == nil })
                            ? WiFiJoinError.namesHidden : WiFiJoinError.notVisible
                    }
                    try iface.associate(to: best, password: password)
                    c.resume()
                } catch let error as WiFiJoinError {
                    c.resume(throwing: error)
                } catch {
                    let ns = error as NSError
                    c.resume(throwing: WiFiJoinError.failed("\(ns.domain) \(ns.code)"))
                }
            }
        }
    }

    public func disassociate() { interface?.disassociate() }
}

/// Moves the Mac onto the camera's access point for the length of `run`'s body and back onto
/// the home network afterwards, whether the body finished, failed or was cancelled.
@MainActor
struct WiFiSwitch {
    let network: any WiFiNetwork
    let home: HomeWiFi
    var joinTimeout: TimeInterval = 90
    var joinRetryPause: TimeInterval = 3
    var addressTimeout: TimeInterval = 30
    var poll: TimeInterval = 0.5
    var rejoinAttempts = 3
    var log: Pocket.Log = { _ in }
    var notice: Pocket.Log = { _ in }

    /// Refuses before anything changes unless the Mac is on the home network: only that network
    /// can be rejoined, with the password from the Keychain.
    func preflight() throws {
        if network.ipv4Addresses().contains(where: CameraSoftAP.isAssociatedIPv4) {
            throw PocketError.notOnHomeNetwork(
                "this Mac has a 192.168.2.x address, the camera's own subnet; join the home Wi-Fi first")
        }
        if let current = network.currentSSID(), current != home.ssid {
            throw PocketError.notOnHomeNetwork(
                "this Mac is on \"\(Sanitize.text(current))\", not \"\(Sanitize.text(home.ssid))\" from the \(HomeWiFi.service) Keychain item, so it could not rejoin it afterwards")
        }
        guard isHome() else { throw PocketError.notOnHomeNetwork("this Mac is not on a Wi-Fi network") }
    }

    /// The body's result and whether the Mac got back on the home network. A failed body's
    /// error is rethrown after the rejoin.
    func run<T>(camera: CameraAccessPoint, _ body: () async throws -> T) async throws -> (T, homeRestored: Bool) {
        let outcome: Result<T, Error>
        do {
            try await joinCamera(camera)
            outcome = .success(try await body())
        } catch {
            outcome = .failure(error)
        }
        let restored = await Task { await restoreHome() }.value
        let homeName = Sanitize.text(home.ssid)
        notice(restored ? "back on \"\(homeName)\""
                        : "could not rejoin \"\(homeName)\"; join it from the Wi-Fi menu")
        return (try outcome.get(), restored)
    }

    private func joinCamera(_ camera: CameraAccessPoint) async throws {
        let deadline = Date().addingTimeInterval(joinTimeout)
        var attempt = 0
        while true {
            attempt += 1
            do {
                try await network.join(ssid: camera.ssid, password: camera.password)
                log("joined the camera's Wi-Fi (attempt \(attempt))")
                break
            } catch {
                try Task.checkCancellation()
                log("camera Wi-Fi join attempt \(attempt): \(error)")
                if case WiFiJoinError.namesHidden = error { throw PocketError.accessPointJoin("\(error)") }
                guard Date().addingTimeInterval(joinRetryPause) < deadline else {
                    throw PocketError.accessPointJoin("\(error)")
                }
                try await Task.sleep(for: .seconds(joinRetryPause))
            }
        }
        guard try await waitUntil(addressTimeout, { network.ipv4Addresses().contains(where: CameraSoftAP.isAssociatedIPv4) })
        else { throw PocketError.noCameraAddress }
        log("camera network address assigned")
    }

    /// Joined to a network that is not the camera's: a routable address outside 192.168.2.x,
    /// and the home network's name when macOS shows it.
    func isHome() -> Bool {
        let routable = network.ipv4Addresses().contains {
            !CameraSoftAP.isAssociatedIPv4($0) && !$0.hasPrefix("169.254.") && !$0.hasPrefix("0.")
        }
        guard routable else { return false }
        return network.currentSSID().map { $0 == home.ssid } ?? true
    }

    func restoreHome() async -> Bool {
        if isHome() { return true }
        for attempt in 1...max(1, rejoinAttempts) {
            do {
                try await network.join(ssid: home.ssid, password: home.password)
            } catch {
                log("home Wi-Fi rejoin attempt \(attempt): \(error)")
            }
            if (try? await waitUntil(addressTimeout, isHome)) == true { return true }
        }
        log("leaving the camera's Wi-Fi so macOS rejoins a known network")
        network.disassociate()
        return (try? await waitUntil(addressTimeout, isHome)) == true
    }

    private func waitUntil(_ seconds: TimeInterval, _ done: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if done() { return true }
            try await Task.sleep(for: .seconds(poll))
        }
        return done()
    }
}
