import Foundation
import OpenCineDJI

/// The camera's answer to `07/45` SetPairingPIN, as upstream's pairing waits read it.
enum PairingReply: Equatable {
    case trusted
    case awaitingApproval
    case deferred
    case refused(UInt8)
    case approvalRequest
    case unexpected

    init(_ f: Duml.Frame) {
        guard f.cmdSet == 0x07 else { self = .unexpected; return }
        if f.cmdId == 0x46 { self = .approvalRequest; return }
        guard f.cmdId == 0x45, f.payload.count >= 2, f.payload[0] == 0 else { self = .unexpected; return }
        switch f.payload[1] {
        case 1: self = .trusted
        case 2: self = .awaitingApproval
        case 6: self = .deferred
        default: self = .refused(f.payload[1])
        }
    }

    /// The camera's `07/46` approval request. Upstream's station commissioning acks any
    /// non-reply flags (DjiAppleMultiviewProvisioner), not only 0x40.
    static func isApprovalRequest(_ f: Duml.Frame) -> Bool {
        f.cmdSet == 0x07 && f.cmdId == 0x46 && f.flags & 0x80 == 0
    }

    /// A Pocket 4 on V01.05 sends `07/46 02` about 19 s after the prompt appears, the same delay
    /// on every run, and afterwards still asks for approval and refuses `07/07` with `e4`. That
    /// is the prompt closing unanswered, not an approval.
    static func isUnansweredPrompt(_ f: Duml.Frame) -> Bool {
        f.cmdSet == 0x07 && f.cmdId == 0x46 && f.payload == [0x02]
    }

    /// The answer to the approval request: addresses swapped, sequence kept, request payload
    /// echoed, as Osmosis answers camera requests (MainActivity.onNotification). Upstream's
    /// `Commands.pairApprovalAck` always sends `00`, which matches the echo only when the camera
    /// sends `00`; a Pocket 4 on V01.05 sends `02`.
    static func approvalAck(for request: Duml.Frame) -> Duml.Frame {
        Duml.Frame(sender: request.receiver, receiver: request.sender, seq: request.seq,
                   flags: Duml.flagResponse, cmdSet: 0x07, cmdId: 0x46, payload: request.payload)
    }
}

/// The `07/07` identity read with upstream's bounded recovery. Right after a fresh on-camera
/// approval it first runs upstream's post-pair wake (DjiAppleConnectionRun camera-AP route, the
/// same order as Mimo): 200 ms, `53/10` with a 2 s reply wait, 600 ms. A missing reply gets one
/// `53/10` wake, a 600 ms pause and one more read (DjiStationCommissioner.kt). A status reply is
/// final, as upstream's StationJoin and GetSSID treat it.
@MainActor
enum IdentityRead {
    enum Outcome: Equatable {
        case identity([UInt8])
        case refused(UInt8)
    }

    nonisolated static func classify(_ payload: [UInt8]) -> Outcome {
        if payload.count > 2, payload[0] == 0 { return .identity(payload) }
        return .refused(payload.first ?? 0xFF)
    }

    static func run(
        afterApproval: Bool,
        exchange: (Duml.Frame, TimeInterval) async throws -> Duml.Frame,
        next: () -> UInt16,
        sleep: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        log: (String) -> Void
    ) async throws -> Outcome {
        if afterApproval {
            try await sleep(0.2)
            try await wake(exchange: exchange, next: next, sleep: sleep, log: log)
        }
        do {
            return classify(try await exchange(Commands.getWifiSsid(id: next()), 12).payload)
        } catch PocketError.timeout {
            log("identity reply missing; sending the Wi-Fi wake once")
            try await wake(exchange: exchange, next: next, sleep: sleep, log: log)
            return classify(try await exchange(Commands.getWifiSsid(id: next()), 12).payload)
        }
    }

    private static func wake(
        exchange: (Duml.Frame, TimeInterval) async throws -> Duml.Frame,
        next: () -> UInt16, sleep: (TimeInterval) async throws -> Void, log: (String) -> Void
    ) async throws {
        do {
            let reply = try await exchange(Commands.session5310(id: next()), 2)
            log("wake: 53/10 answered \(Duml.hex(reply.payload))")
        } catch PocketError.timeout {
            log("wake: 53/10 no reply, continuing")
        }
        try await sleep(0.6)
    }
}
