import Foundation
import OpenCineDJI

/// Brings the camera onto the home network and returns a verified datalink to it. BLE is used
/// to pair, read the camera's identity, and run upstream's `StationJoin` (07/39 role read,
/// 07/48 station role, 07/47 join) when the camera is not already on the network.
@MainActor
struct StationLinker {
    let ble: BluetoothSession
    let options: Pocket.ConnectOptions

    struct Result {
        let link: Datalink
        let host: String
        let identity: [UInt8]
    }

    func open() async throws -> Result {
        let log = options.log
        try await ble.connectAndPair(scanSeconds: options.scanSeconds)
        let read = try await IdentityRead.run(
            afterApproval: ble.approvedNow,
            exchange: { try await ble.exchange($0, timeout: $1) }, next: { ble.seq() }, log: log)
        let identity: [UInt8]
        switch read {
        case .identity(let bytes): identity = bytes
        case .refused(let code): throw PocketError.identityRefused(code)
        }
        log("identity read over BLE (\(identity.count) bytes)")
        let role = try await ble.exchange(MulticamCommands.wifiWorkMode(seq: ble.seq()), timeout: 12).payload
        log("camera network role \(Duml.hex(role)) (00 01 = station)")
        if role == [0, 1], let hit = try await sweep(identity: identity, patience: 20) { return hit }

        let home = try HomeWiFi.load()
        log("home network credentials loaded from Keychain")
        guard let model = ble.model else { throw PocketError.notFound }
        var join = StationJoin(model: model, ssid: home.ssid, password: home.password, hotspot: false)
        // Experimental skips upstream's 08/02 E1 "select Video mode" write: the only camera
        // setting this tool changes is the network role.
        join.experimental = true
        var verified: Result?
        let outcome = try await join.run(
            identity: identity,
            exchange: { try await ble.exchange($0, timeout: $1) },
            send: { ble.link.send($0) },
            next: { ble.seq() },
            status: { log("station: \($0)") },
            hotspotReady: { true },
            verifyOnNetwork: {
                if let hit = try await sweepOnce(identity: identity) { verified = hit; return true }
                return false
            },
            log: { log("station: \($0)") })
        log("station: join outcome \(outcome)")
        if let verified { return verified }
        guard let hit = try await sweep(identity: identity, patience: 60) else { throw PocketError.notOnNetwork }
        return hit
    }

    private func sweep(identity: [UInt8], patience: TimeInterval) async throws -> Result? {
        let deadline = Date().addingTimeInterval(patience)
        repeat {
            if let hit = try await sweepOnce(identity: identity) { return hit }
            try await Task.sleep(for: .seconds(2))
        } while Date() < deadline
        return nil
    }

    private func sweepOnce(identity: [UInt8]) async throws -> Result? {
        guard let iface = LanSweep.primaryInterface() else {
            throw PocketError.disconnected("this Mac has no LAN IPv4 address")
        }
        let hosts = await LanSweep.candidates(on: iface)
        options.log("\(iface.name) sweep found \(hosts.count) host(s) answering TCP 7001")
        let token = ble.model?.pairingToken ?? "osmo"
        for host in hosts {
            if let link = await Pocket.verifiedLink(
                host: host, token: token, log: options.log, matches: { $0 == identity }) {
                return Result(link: link, host: host, identity: identity)
            }
        }
        return nil
    }
}
