import Darwin
import Foundation
import OpenCineDJI
import Testing
@testable import PocketKit

/// A loopback stand-in for the camera's UDP 9004 end: answers the handshake with a 0x00 datagram
/// plus a 34-byte telemetry window, replies to 07/07, 02/02, 02/01, 02/E1 and the gimbal's
/// 04/4C and 04/50, and pushes 02/80 status, 0D/02 battery and 04/05 attitude.
final class FakeCamera: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let queue = DispatchQueue(label: "fake-camera")
    private var source: DispatchSourceRead?
    private var peer = sockaddr_in()
    private var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    private let lock = NSLock()
    private var _commands: [Duml.Frame] = []
    private var _acks = 0
    var answersHandshake = true
    var identity: [UInt8] = [0, 4, 0, 0x54, 0x45, 0x53, 0x54]
    var recording = false
    var ignoresRecord = false
    /// Stop commands acknowledged but ignored before one takes effect.
    var ignoredStops = 0
    var mode: UInt8 = 0x01
    var ignoresMode = false
    var shutters = 0
    var refusesShutter = false
    var battery: (percent: UInt8, charging: Bool)?
    var gimbalFamily: UInt8 = 2
    var tilt: UInt8 = 0
    let window: UInt16 = 0x3210
    static let host = String(cString: inet_ntoa(in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)))

    var commands: [Duml.Frame] { lock.withLock { _commands } }
    var acks: Int { lock.withLock { _acks } }

    init() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        self.fd = fd
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw POSIXError(.EADDRINUSE) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: addr.sin_port)
        _ = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.read() }
        src.resume()
        source = src
    }

    deinit {
        source?.cancel()
        close(fd)
    }

    private func read() {
        var buf = [UInt8](repeating: 0, count: 2048)
        let n = withUnsafeMutablePointer(to: &peer) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &peerLen) }
        }
        guard n >= 8 else { return }
        let d = Array(buf[0..<n])
        switch d[6] {
        case 0x00:
            guard answersHandshake else { return }
            reply(DumlTransport.transportHeader(pktType: 0x00, payloadLen: 0, sessionId: 1, seq: 0))
            var telemetry = DumlTransport.transportHeader(pktType: 0x01, payloadLen: 26, sessionId: 1, seq: window)
            telemetry += [UInt8](repeating: 0, count: 26)
            reply(telemetry)
        case 0x04:
            lock.withLock { _acks += 1 }
        case 0x05:
            for f in DumlTransport.scanFrames(d) {
                lock.withLock { _commands.append(f) }
                answer(f)
            }
        default: break
        }
    }

    private func answer(_ f: Duml.Frame) {
        func respond(_ payload: [UInt8]) {
            let r = Duml.Frame(sender: f.receiver, receiver: f.sender, seq: f.seq, flags: Duml.flagResponse,
                               cmdSet: f.cmdSet, cmdId: f.cmdId, payload: payload)
            send(r)
        }
        switch (f.cmdSet, f.cmdId) {
        case (0x07, 0x07): respond(identity)
        case (0x02, 0x02):
            if f.payload == [0], ignoredStops > 0 {
                ignoredStops -= 1
            } else if !ignoresRecord {
                recording = f.payload == [1]
            }
            respond([0])
            pushStatus()
        case (0x02, 0x01):
            shutters += 1
            respond([mode == 0x17 && !refusesShutter ? 0x00 : 0xD9])
        case (0x02, 0xE1):
            if !ignoresMode, let m = f.payload.first { mode = m }
            respond([0])
            pushStatus()
        case (0x04, 0x4C):
            switch f.payload {
            case [0x02, 0x08]: gimbalFamily = 2
            case [0x01, 0x08]: gimbalFamily = 1
            case [0x00, 0x08]: gimbalFamily = 0
            default: break
            }
            respond([0])
            pushAttitude()
        case (0x04, 0x50):
            if f.payload == [0x01, 0x04, 0x05] {
                respond([0x00, 0x01, 0x04, 0x01, tilt, 0x05, 0x01, 0x01])
                pushAttitude()
            } else if f.payload.count == 4, f.payload[1] == 0x04 {
                tilt = f.payload[3]
                respond([0, 0])
            }
        case (0x00, 0x99):
            pushStatus()
            pushBattery()
            pushAttitude()
        default: break
        }
    }

    /// 02/80: flags word (bit 7 = recording), total/free MB at @5/@9, remaining @17, elapsed @29,
    /// shooting mode @57.
    func pushStatus() {
        var p = [UInt8](repeating: 0, count: 60)
        if recording { p[0] = 0x80 }
        func put32(_ v: UInt32, _ at: Int) { for i in 0..<4 { p[at + i] = UInt8((v >> (8 * i)) & 0xFF) } }
        put32(122_000, 5)
        put32(100_000, 9)
        put32(3600, 17)
        p[57] = mode
        send(Duml.Frame(sender: 0x01, receiver: 0x02, seq: 0x0700, flags: Duml.flagNotify,
                        cmdSet: 0x02, cmdId: 0x80, payload: p))
    }

    /// 0D/02: percent @20, charging @32.
    func pushBattery() {
        guard let battery else { return }
        var p = [UInt8](repeating: 0, count: 34)
        p[20] = battery.percent
        p[32] = battery.charging ? 1 : 0
        send(Duml.Frame(sender: 0x0B, receiver: 0x02, seq: 0x0701, flags: Duml.flagNotify,
                        cmdSet: 0x0D, cmdId: 0x02, payload: p))
    }

    /// 04/05: 50 bytes, mode family in the top two bits of @6.
    func pushAttitude() {
        var p = [UInt8](repeating: 0, count: 50)
        p[6] = gimbalFamily << 6
        send(Duml.Frame(sender: 0x04, receiver: 0x02, seq: 0x0702, flags: Duml.flagNotify,
                        cmdSet: 0x04, cmdId: 0x05, payload: p))
    }

    private func send(_ f: Duml.Frame) {
        let duml = Duml.encode(f)
        let routing = DumlTransport.routingHeader(seq: 0, cmdCounter: 0)
        reply(DumlTransport.transportHeader(pktType: 0x03, payloadLen: routing.count + duml.count,
                                            sessionId: 1, seq: 0) + routing + duml)
    }

    private func reply(_ bytes: [UInt8]) {
        withUnsafePointer(to: &peer) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(fd, bytes, bytes.count, 0, $0, peerLen) }
        }
    }
}
