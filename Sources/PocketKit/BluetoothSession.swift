import Foundation
import OpenCineDJI

/// BLE side of the connect: scan, GATT, OpenCine's pairing handshake, and request/reply helpers.
@MainActor
final class BluetoothSession {
    let link = BleLink()
    let nameFilter: String
    let log: Pocket.Log
    var model: CameraModel?
    var modelId: Int?
    private var heartbeat: Timer?
    private var nextSeq: UInt16 = 0x1100

    init(nameFilter: String, log: @escaping Pocket.Log) {
        self.nameFilter = nameFilter
        self.log = log
    }

    func seq() -> UInt16 {
        nextSeq &+= 1
        return nextSeq
    }

    static func scan(link: BleLink, seconds: TimeInterval, nameFilter: String?) async throws -> [Sighting] {
        try await link.waitPoweredOn()
        var best: [UUID: Sighting] = [:]
        await link.scan(seconds: seconds) { s in
            if let nameFilter, !s.name.lowercased().contains(nameFilter.lowercased()) { return }
            let prev = best[s.peripheral.identifier]
            if prev == nil || s.name != "DJI camera" { best[s.peripheral.identifier] = s }
        }
        return best.values.sorted { $0.rssi > $1.rssi }
    }

    func find(seconds: TimeInterval) async throws -> Sighting {
        try await link.waitPoweredOn()
        var hit: Sighting?
        await link.scan(seconds: seconds) { [nameFilter] s in
            if hit == nil, s.name.lowercased().contains(nameFilter.lowercased()) { hit = s }
        }
        guard let hit else { throw PocketError.notFound }
        return hit
    }

    func connectAndPair(scanSeconds: TimeInterval) async throws {
        let s = try await find(seconds: scanSeconds)
        model = s.model
        modelId = s.modelId
        log("found \(Sanitize.text(s.name)) rssi=\(s.rssi) model=\(Sanitize.text(s.model.name))")
        link.onFrame = { [weak self] f in self?.handle(f) }
        for attempt in 1...4 {
            if try await pair(s, attempt: attempt) { break }
            if attempt == 4 { throw PocketError.pairingDeferred }
            await link.disconnectAndWait()
            try await Task.sleep(for: .seconds(3))
        }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.link.send(Commands.sessionKeepalive()) }
        }
    }

    /// One GATT connect and pairing attempt. False when the camera defers (00 06).
    private func pair(_ s: Sighting, attempt: Int) async throws -> Bool {
        try await link.connect(s.peripheral)
        log("gatt: notifying, pairing armed")
        link.send(Commands.sessionWake())
        let pin = Commands.setPairingPin(pin: s.model.pairingToken)
        let reply = try await link.request(pin, timeout: 10, label: "SetPairingPIN reply") {
            $0.cmdSet == 0x07 && ($0.cmdId == 0x45 || $0.cmdId == 0x46)
        }
        let code = reply.payload.count >= 2 ? reply.payload[1] : 0xFF
        switch (reply.cmdId, code) {
        case (0x45, 1):
            log("pair: camera already trusts this app identity")
        case (0x45, 2):
            log("pair: accept the pairing prompt on the camera screen (waiting 90 s)")
            _ = try await link.request(nil, timeout: 90, label: "on-camera approval") {
                $0.cmdSet == 0x07 && $0.cmdId == 0x46
            }
            log("pair: approved on camera")
        case (0x45, 6):
            log("pair: camera deferred pairing, attempt \(attempt)")
            return false
        case (0x45, 3):
            throw PocketError.pairingRejected
        case (0x46, _):
            log("pair: approval request arrived directly")
        default:
            log("pair: unexpected reply \(Duml.hex(reply.payload, limit: 16))")
        }
        return true
    }

    private func handle(_ f: Duml.Frame) {
        if f.cmdSet == 0x07, f.cmdId == 0x46, f.flags == Duml.flagRequest {
            link.send(Commands.pairApprovalAck(seq: f.seq))
        }
    }

    func exchange(_ frame: Duml.Frame, timeout: TimeInterval) async throws -> Duml.Frame {
        try await link.request(frame, timeout: timeout, label: String(format: "%02x/%02x reply", frame.cmdSet, frame.cmdId)) {
            $0.cmdSet == frame.cmdSet && $0.cmdId == frame.cmdId && $0.flags & 0x80 != 0 && $0.seq == frame.seq
        }
    }

    func close() {
        heartbeat?.invalidate()
        heartbeat = nil
        link.disconnect()
    }
}
