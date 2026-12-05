import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

@MainActor
@Suite struct PairingTests {
    func frame(_ cmdId: UInt8, _ payload: [UInt8], flags: UInt8 = 0xC0, seq: UInt16 = 7) -> Duml.Frame {
        Duml.Frame(sender: 0x07, receiver: 0x02, seq: seq, flags: flags, cmdSet: 0x07, cmdId: cmdId, payload: payload)
    }

    @Test func pairingRepliesAreClassifiedByStatusByte() {
        #expect(PairingReply(frame(0x45, [0, 1])) == .trusted)
        #expect(PairingReply(frame(0x45, [0, 2])) == .awaitingApproval)
        #expect(PairingReply(frame(0x45, [0, 6])) == .deferred)
        #expect(PairingReply(frame(0x45, [0, 3])) == .refused(3))
        #expect(PairingReply(frame(0x46, [0], flags: 0x40)) == .approvalRequest)
        #expect(PairingReply(frame(0x45, [1])) == .unexpected)
    }

    @Test func anyNonReplyFlagsCountAsAnApprovalRequest() {
        #expect(PairingReply.isApprovalRequest(frame(0x46, [2], flags: 0x40)))
        #expect(PairingReply.isApprovalRequest(frame(0x46, [2], flags: 0x00)))
        #expect(!PairingReply.isApprovalRequest(frame(0x46, [2], flags: 0xC0)))
        #expect(!PairingReply.isApprovalRequest(frame(0x45, [0, 2], flags: 0x40)))
    }

    @Test func approvalAckEchoesTheRequestBackToItsSender() {
        let ack = PairingReply.approvalAck(for: frame(0x46, [2], flags: 0x40, seq: 0x1234))
        #expect(ack == Duml.Frame(sender: 0x02, receiver: 0x07, seq: 0x1234, flags: Duml.flagResponse,
                                  cmdSet: 0x07, cmdId: 0x46, payload: [2]))
        #expect(PairingReply.approvalAck(for: frame(0x46, [0], flags: 0x40)).payload
            == Commands.pairApprovalAck(seq: 7).payload)
    }

    @Test func onlyTheTwoByteIsAnUnansweredPrompt() {
        #expect(PairingReply.isUnansweredPrompt(frame(0x46, [2], flags: 0x40)))
        #expect(!PairingReply.isUnansweredPrompt(frame(0x46, [0], flags: 0x40)))
        #expect(!PairingReply.isUnansweredPrompt(frame(0x46, [], flags: 0x40)))
    }

    @Test func identityPayloadNeedsZeroStatusAndAName() {
        #expect(IdentityRead.classify([0, 4, 0x41, 0x42, 0x43, 0x44]) == .identity([0, 4, 0x41, 0x42, 0x43, 0x44]))
        #expect(IdentityRead.classify([0xE4]) == .refused(0xE4))
        #expect(IdentityRead.classify([0, 0]) == .refused(0))
        #expect(IdentityRead.classify([]) == .refused(0xFF))
    }

    /// Scripted camera: each 07/07 or 53/10 pops the next scripted answer (nil = no reply).
    @MainActor final class Script {
        var ssid: [[UInt8]?]
        var wake: [UInt8]?
        var trace: [String] = []
        var seq: UInt16 = 0
        init(ssid: [[UInt8]?], wake: [UInt8]? = nil) { self.ssid = ssid; self.wake = wake }

        func exchange(_ f: Duml.Frame, _ timeout: TimeInterval) throws -> Duml.Frame {
            let op = String(format: "%02x/%02x", f.cmdSet, f.cmdId)
            trace.append(op)
            let answer = f.cmdSet == 0x53 ? wake : (ssid.isEmpty ? nil : ssid.removeFirst())
            guard let answer else { throw PocketError.timeout(op) }
            return Duml.Frame(sender: 7, receiver: 2, seq: f.seq, flags: 0xC0,
                              cmdSet: f.cmdSet, cmdId: f.cmdId, payload: answer)
        }

        func run(afterApproval: Bool) async throws -> IdentityRead.Outcome {
            try await IdentityRead.run(
                afterApproval: afterApproval,
                exchange: { try self.exchange($0, $1) },
                next: { self.seq += 1; return self.seq },
                sleep: { self.trace.append("sleep \($0)") },
                log: { _ in })
        }
    }

    static let name: [UInt8] = [0, 3, 0x41, 0x42, 0x43]

    @Test func trustedCameraIsReadOnceWithoutWaking() async throws {
        let cam = Script(ssid: [Self.name])
        #expect(try await cam.run(afterApproval: false) == .identity(Self.name))
        #expect(cam.trace == ["07/07"])
    }

    @Test func freshApprovalWakesTheCameraBeforeTheRead() async throws {
        let cam = Script(ssid: [Self.name], wake: nil)
        #expect(try await cam.run(afterApproval: true) == .identity(Self.name))
        #expect(cam.trace == ["sleep 0.2", "53/10", "sleep 0.6", "07/07"])
    }

    @Test func missingReplyGetsOneWakeAndOneMoreRead() async throws {
        let cam = Script(ssid: [nil, Self.name], wake: [1, 0, 0, 0])
        #expect(try await cam.run(afterApproval: false) == .identity(Self.name))
        #expect(cam.trace == ["07/07", "53/10", "sleep 0.6", "07/07"])
    }

    @Test func secondMissingReplyGivesUp() async {
        let cam = Script(ssid: [nil, nil], wake: [1, 0, 0, 0])
        await #expect(throws: PocketError.self) { try await cam.run(afterApproval: false) }
        #expect(cam.trace == ["07/07", "53/10", "sleep 0.6", "07/07"])
    }

    @Test func refusedStatusIsFinalWithoutRetry() async throws {
        let cam = Script(ssid: [[0xE4], Self.name])
        #expect(try await cam.run(afterApproval: false) == .refused(0xE4))
        #expect(cam.trace == ["07/07"])
    }
}
