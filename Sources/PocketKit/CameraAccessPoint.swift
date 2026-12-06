import Foundation
import OpenCineDJI

/// The camera's own Wi-Fi network, read over Bluetooth. Never printed or logged; `description`
/// is redacted.
public struct CameraAccessPoint: CustomStringConvertible, Sendable {
    public let ssid: String
    public let password: String

    public var description: String {
        "CameraAccessPoint(ssid: \(ssid.utf8.count) bytes, password: \(password.utf8.count) bytes)"
    }

    /// Builds the network from the `07/07` and `07/0E` reply payloads (`[status][len][utf8]`),
    /// following upstream's `wifiString`: a value is taken whenever one is present, and a bare
    /// status byte or an `E0`-`EF` status is a refusal. A camera still in the station role answers
    /// `07/07` with the home network's name, so that name is refused too.
    static func parse(ssidReply: [UInt8], passwordReply: [UInt8], homeSSID: String?) throws -> CameraAccessPoint {
        let ssid = try value(ssidReply, what: "network name")
        let password = try value(passwordReply, what: "password")
        guard (1...32).contains(ssid.utf8.count) else { throw PocketError.accessPointInvalid("network name length") }
        guard (8...63).contains(password.utf8.count) else {
            throw PocketError.accessPointInvalid("password is \(password.utf8.count) bytes; a WPA passphrase is 8-63")
        }
        guard ssid != homeSSID else {
            throw PocketError.accessPointInvalid("camera named the home network; it is still in station mode")
        }
        guard CameraSoftAP.isOsmoSoftAPSSID(ssid) else {
            throw PocketError.accessPointInvalid("\"\(Sanitize.text(ssid))\" does not look like a DJI camera network")
        }
        return CameraAccessPoint(ssid: ssid, password: password)
    }

    private static func value(_ payload: [UInt8], what: String) throws -> String {
        let status = payload.first ?? 0xFF
        let text = Duml.unpackStatusString(payload)
        if !text.isEmpty { return text }
        if payload.count <= 1 || (0xE0...0xEF).contains(status) { throw PocketError.accessPointRefused(what, status) }
        throw PocketError.accessPointInvalid("empty \(what)")
    }
}

/// Upstream's camera-AP credential read (DjiAppleConnectionRun): `07/48 00` back to the access
/// point role when the camera is a station, `53/10` to wake the AP, then `07/07` and `07/0E`, each
/// retried for up to 12 s. Only lengths reach the log.
@MainActor
enum AccessPointRead {
    static func run(
        homeSSID: String?,
        exchange: (Duml.Frame, TimeInterval) async throws -> Duml.Frame,
        next: () -> UInt16,
        sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        log: (String) -> Void
    ) async throws -> CameraAccessPoint {
        let role = try await exchange(MulticamCommands.wifiWorkMode(seq: next()), 12).payload
        if role == [0, 1] {
            log("camera is on the home network; switching it back to its own access point")
            let reply = try await exchange(MulticamCommands.stationMode(false, seq: next()), 12).payload
            guard reply == [0] || reply == [0, 0] else {
                throw PocketError.notConfirmed("camera refused to leave station mode (\(Duml.hex(reply, limit: 8)))")
            }
            try await sleep(2)
        }
        do {
            _ = try await exchange(Commands.session5310(id: next()), 2)
        } catch PocketError.timeout {
            log("wake: 53/10 no reply, continuing")
        }
        try await sleep(0.6)
        let ssid = try await read(Commands.getWifiSsid(id: next()), what: "network name",
                                  exchange: exchange, sleep: sleep, log: log)
        let password = try await read(Commands.getWifiPassword(id: next()), what: "password",
                                      exchange: exchange, sleep: sleep, log: log)
        let ap = try CameraAccessPoint.parse(ssidReply: ssid, passwordReply: password, homeSSID: homeSSID)
        log("camera Wi-Fi details read over Bluetooth (\(ap.ssid.utf8.count)-byte name, \(ap.password.utf8.count)-byte password)")
        return ap
    }

    private static func read(
        _ frame: Duml.Frame, what: String,
        exchange: (Duml.Frame, TimeInterval) async throws -> Duml.Frame,
        sleep: (TimeInterval) async throws -> Void, log: (String) -> Void
    ) async throws -> [UInt8] {
        for attempt in 1...3 {
            do {
                return try await exchange(frame, 4).payload
            } catch PocketError.timeout {
                log("camera Wi-Fi \(what): no reply (attempt \(attempt))")
                try await sleep(0.4)
            }
        }
        throw PocketError.timeout("the camera's Wi-Fi \(what)")
    }
}
