import Foundation
import OpenCineDJI

/// BLE side of the connect: scan, GATT, OpenCine's pairing handshake, and request/reply helpers.
@MainActor
final class BluetoothSession {
    let link = BleLink()
    let nameFilter: String
    let pinnedId: UUID?
    let confirmPin: Pocket.ConfirmPin?
    let log: Pocket.Log
    private(set) var pairedId: UUID?
    private(set) var approvedNow = false
    private var requestsSeen: Set<UInt16> = []
    var model: CameraModel?
    var modelId: Int?
    private var heartbeat: Timer?
    private var nextSeq: UInt16 = 0x1100

    init(nameFilter: String, pinnedId: UUID? = nil, confirmPin: Pocket.ConfirmPin? = nil,
         log: @escaping Pocket.Log) {
        self.nameFilter = nameFilter
        self.pinnedId = pinnedId
        self.confirmPin = confirmPin
        self.log = log
    }

    func seq() -> UInt16 {
        nextSeq &+= 1
        return nextSeq
    }

    static func merge(into best: inout [UUID: Sighting], _ s: Sighting) {
        let id = s.peripheral.identifier
        guard let prev = best[id] else { best[id] = s; return }
        best[id] = Sighting(
            peripheral: s.peripheral, name: s.name != "DJI camera" ? s.name : prev.name, rssi: s.rssi,
            modelId: s.modelId ?? prev.modelId, model: s.modelId != nil ? s.model : prev.model,
            isDji: prev.isDji || s.isDji)
    }

    static func scan(link: BleLink, seconds: TimeInterval, nameFilter: String?) async throws -> [Sighting] {
        try await link.waitPoweredOn()
        var best: [UUID: Sighting] = [:]
        await link.scan(seconds: seconds) { merge(into: &best, $0) }
        return best.values
            .filter { s in nameFilter.map { s.name.lowercased().contains($0.lowercased()) } ?? true }
            .sorted { $0.rssi > $1.rssi }
    }

    /// The one camera this session may talk to. Only adverts carrying DJI's company id count; a
    /// pinned camera is taken as soon as it is seen, otherwise the whole scan window is used so a
    /// second camera is noticed before anything is pinned.
    func find(seconds: TimeInterval) async throws -> Sighting {
        try await link.waitPoweredOn()
        var seen: [UUID: Sighting] = [:]
        let pinned = pinnedId
        await link.scan(seconds: seconds, until: { pinned.map { seen[$0]?.isDji == true } ?? false }) {
            Self.merge(into: &seen, $0)
        }
        let unverified = seen.values.filter { !$0.isDji }.count
        if unverified > 0 { log("ignored \(unverified) device(s) that match by name but do not carry DJI's company id") }
        let candidates = seen.values.map { Candidate(id: $0.peripheral.identifier, name: $0.name, verified: $0.isDji) }
        let choice = try CameraPin.choose(candidates, pinned: pinnedId, nameFilter: nameFilter)
        guard let hit = seen[choice.id] else { throw PocketError.notFound }
        if choice.needsPin {
            let name = Sanitize.text(hit.name), model = Sanitize.text(hit.model.name)
            guard let confirmPin else {
                throw PocketError.pinNotConfirmed(
                    "first pairing needs you to confirm \(name) (\(model)): run from a terminal to answer the prompt, or pass --yes")
            }
            guard confirmPin(name, model) else {
                throw PocketError.pinNotConfirmed("camera \(name) not confirmed; nothing was sent to it")
            }
        }
        return hit
    }

    func connectAndPair(scanSeconds: TimeInterval) async throws {
        let s = try await find(seconds: scanSeconds)
        model = s.model
        modelId = s.modelId
        pairedId = s.peripheral.identifier
        log("found \(Sanitize.text(s.name)) rssi=\(s.rssi) model=\(Sanitize.text(s.model.name))")
        link.onFrame = { [weak self] f in self?.handle(f) }
        for attempt in 1...4 {
            if try await pair(s, attempt: attempt) { break }
            if attempt == 4 { throw PocketError.pairingDeferred }
            await link.disconnectAndWait()
            try await Task.sleep(for: .seconds(3))
        }
        link.send(Commands.sessionKeepalive())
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
        switch PairingReply(reply) {
        case .trusted:
            log("pair: camera already trusts this app identity")
        case .awaitingApproval:
            log("pair: accept the pairing prompt on the camera screen (waiting 90 s)")
            let answer = try await link.request(nil, timeout: 90, label: "on-camera approval") {
                $0.cmdSet == 0x07 && $0.cmdId == 0x46
            }
            if PairingReply.isUnansweredPrompt(answer) { throw PocketError.approvalNotGiven }
            approvedNow = true
            log("pair: approved on camera")
        case .deferred:
            log("pair: camera deferred pairing, attempt \(attempt)")
            return false
        case .refused(let code):
            throw PocketError.pairingRejected(code)
        case .approvalRequest:
            if PairingReply.isUnansweredPrompt(reply) { throw PocketError.approvalNotGiven }
            approvedNow = true
            log("pair: approval request arrived directly")
        case .unexpected:
            log("pair: unexpected reply \(Duml.hex(reply.payload, limit: 16))")
        }
        return true
    }

    private func handle(_ f: Duml.Frame) {
        if PairingReply.isApprovalRequest(f) {
            link.send(PairingReply.approvalAck(for: f))
            log(String(format: "pair: approval acknowledged (07/46 flags %02x payload %@)",
                       f.flags, Duml.hex(f.payload, limit: 8)))
        } else if f.flags & 0x80 == 0, requestsSeen.insert(UInt16(f.cmdSet) << 8 | UInt16(f.cmdId)).inserted {
            log(String(format: "ble: camera request %02x/%02x flags %02x (not answered)", f.cmdSet, f.cmdId, f.flags))
        } else if f.cmdSet == 0x07 {
            let secret = f.cmdId == 0x07 || f.cmdId == 0x0E
            let body = secret ? "status \(f.payload.first.map { String(format: "%02x", $0) } ?? "-"), \(f.payload.count) bytes"
                : Duml.hex(f.payload, limit: 8)
            log(String(format: "ble: rx 07/%02x flags %02x from %02x to %02x seq %04x: %@",
                       f.cmdId, f.flags, f.sender, f.receiver, f.seq, body))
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
