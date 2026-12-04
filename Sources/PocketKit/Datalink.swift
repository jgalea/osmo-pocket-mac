import Foundation
import Network
import OpenCineDJI

public enum DatalinkError: Error, CustomStringConvertible {
    case connect(String)
    case noHandshake
    case timeout(String)
    case closed

    public var description: String {
        switch self {
        case .connect(let s): "datalink connect failed: \(s)"
        case .noHandshake: "camera never answered the datalink handshake"
        case .timeout(let s): "timed out waiting for \(s)"
        case .closed: "datalink closed"
        }
    }
}

/// The DUML-over-UDP datalink to a camera on the LAN: TCP 7001 poke held open, UDP 9004
/// handshake, then wrapped DUML commands with a 40 Hz window ACK. A macOS port of the
/// minimum of OpenCine's iOS `DjiAppleDatalink` (no live video, no gimbal, no media
/// download). Byte layout comes from OpenCineDJI's `DumlTransport`.
@MainActor
public final class Datalink {
    public let host: String
    private let port: UInt16
    private let pokePort: UInt16?
    private let pairingToken: String

    private var tcp: NWConnection?
    private var udp: NWConnection?
    private var ackTimer: DispatchSourceTimer?
    private var keepaliveTimer: DispatchSourceTimer?
    private var closed = false

    private var sessionId: UInt16 = 0
    private var baseSeq: UInt16 = 0
    private var udpSeq: UInt16 = 0
    private var dumlSeq: UInt16 = 0xA000
    private var cmdCounter: UInt8 = 0
    private var admission = DatalinkHandshakeAdmission()
    private var windows = DumlTransport.AckWindows()
    private var videoCursor: UInt16?
    private var telemetryCursor: UInt16?

    private final class Waiter {
        let match: (Duml.Frame) -> Bool
        let cont: CheckedContinuation<Duml.Frame, Error>
        init(_ match: @escaping (Duml.Frame) -> Bool, _ cont: CheckedContinuation<Duml.Frame, Error>) {
            self.match = match
            self.cont = cont
        }
    }
    private var waiters: [Waiter] = []

    public var onFrame: ((Duml.Frame) -> Void)?
    public private(set) var datagramsIn = 0
    public var handshakeAcked: Bool { admission.initialCommandSequence != nil }

    /// `pokePort` nil skips the TCP poke (tests). The poke socket stays open for the session:
    /// closing it RSTs the camera's datalink.
    public init(host: String, pairingToken: String, port: UInt16 = 9004, pokePort: UInt16? = 7001) {
        self.host = host
        self.port = port
        self.pokePort = pokePort
        self.pairingToken = pairingToken
    }

    public func open(
        register: Bool, subscriptionKeys: [String] = Commands.subscriptionKeys, handshakeAttempts: Int = 10
    ) async throws {
        if let pokePort { try await poke(pokePort) }
        sessionId = UInt16.random(in: 0x1000...0xFFFE)
        baseSeq = UInt16.random(in: 0x1000...0xF000) & 0xFFF8
        udpSeq = 0
        admission.reset(epoch: 0)

        let conn = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .udp)
        udp = conn
        try await start(conn, timeout: 5, label: "UDP \(port)")
        receive(conn)

        for _ in 1...handshakeAttempts {
            if closed { throw DatalinkError.closed }
            write(DumlTransport.handshakeDatagram(sessionId: sessionId, seq: udpSeq, baseSeq: baseSeq))
            udpSeq &+= 8
            for _ in 0..<7 where !handshakeAcked {
                try await Task.sleep(for: .milliseconds(50))
            }
            if handshakeAcked { break }
        }
        guard let initial = admission.initialCommandSequence else { throw DatalinkError.noHandshake }
        udpSeq = initial
        sendAck()
        if register { completeRegistration(subscriptionKeys: subscriptionKeys) }
        startTimers()
    }

    /// Register (device info, presence, gimbal init) and subscribe to status keys.
    public func completeRegistration(subscriptionKeys: [String] = Commands.subscriptionKeys) {
        send(Commands.appDeviceInfo(seq: 0))
        send(Commands.appPresenceFrame(seq: 0))
        send(Commands.gimbalInit(seq: 0))
        sendAck()
        var subId = Commands.firstSubId
        for key in subscriptionKeys {
            send(Commands.subscribe(key: key, subId: subId, seq: 0))
            subId += 1
        }
        sendAck()
    }

    /// Wrap and send one DUML frame (pktType 0x05). Returns the DUML seq it was stamped with.
    @discardableResult
    public func send(_ frame: Duml.Frame) -> UInt16 {
        cmdCounter &+= 1
        var f = frame
        f.seq = dumlSeq
        dumlSeq &+= 1
        let routing = DumlTransport.routingHeader(seq: udpSeq, cmdCounter: cmdCounter)
        let duml = Duml.encode(f)
        write(DumlTransport.transportHeader(
            pktType: DumlTransport.PktType.command.rawValue, payloadLen: routing.count + duml.count,
            sessionId: sessionId, seq: udpSeq) + routing + duml)
        udpSeq &+= 8
        return f.seq
    }

    /// Send `frame` and wait for the camera's reply with the same set/id and seq.
    public func request(_ frame: Duml.Frame, timeout: TimeInterval, label: String) async throws -> Duml.Frame {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Duml.Frame, Error>) in
            var stamped: UInt16 = 0
            let waiter = Waiter({ f in
                f.cmdSet == frame.cmdSet && f.cmdId == frame.cmdId && f.flags & 0x80 != 0 && f.seq == stamped
            }, c)
            waiters.append(waiter)
            stamped = send(frame)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let i = self.waiters.firstIndex(where: { $0 === waiter }) else { return }
                    self.waiters.remove(at: i).cont.resume(throwing: DatalinkError.timeout(label))
                }
            }
        }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        ackTimer?.cancel()
        keepaliveTimer?.cancel()
        udp?.cancel()
        tcp?.cancel()
        for w in waiters { w.cont.resume(throwing: DatalinkError.closed) }
        waiters.removeAll()
    }

    // MARK: - internals

    private func poke(_ pokePort: UInt16) async throws {
        let conn = NWConnection(host: .init(host), port: .init(rawValue: pokePort)!, using: .tcp)
        tcp = conn
        try await start(conn, timeout: 3, label: "TCP \(pokePort)")
        conn.send(content: Data(Duml.encode(Commands.setPairingPin(pin: pairingToken))),
                  completion: .idempotent)
        Self.drain(conn)
        try await Task.sleep(for: .milliseconds(400))
    }

    /// The camera pushes 0x21/0x06 on the poke socket about 3 times a second; read and drop it
    /// so the receive window never fills.
    nonisolated private static func drain(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, complete, error in
            guard !complete, error == nil else { return }
            drain(conn)
        }
    }

    private func start(_ conn: NWConnection, timeout: TimeInterval, label: String) async throws {
        conn.start(queue: .main)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            switch conn.state {
            case .ready: return
            case .failed(let e): throw DatalinkError.connect("\(label): \(e)")
            case .cancelled: throw DatalinkError.closed
            case .waiting(let e) where label.hasPrefix("TCP"): throw DatalinkError.connect("\(label): \(e)")
            default: try await Task.sleep(for: .milliseconds(25))
            }
        }
        conn.cancel()
        throw DatalinkError.connect("\(label): not ready after \(Int(timeout)) s")
    }

    private func write(_ bytes: [UInt8]) {
        guard !closed, let udp else { return }
        udp.send(content: Data(bytes), completion: .idempotent)
    }

    private func receive(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if let data { self.ingest([UInt8](data)) }
                if error == nil { self.receive(conn) }
            }
        }
    }

    func ingest(_ d: [UInt8]) {
        datagramsIn += 1
        admission.receive(d, epoch: 0)
        windows = windows.advancing(datagram: d)
        guard d.count >= 8 else { return }
        switch d[6] {
        case DumlTransport.PktType.video.rawValue:
            videoCursor = DumlTransport.transportSeq(d)
            return
        case DumlTransport.PktType.telemetry.rawValue where d.count == 34:
            telemetryCursor = UInt16(d[10]) | (UInt16(d[11]) << 8)
        default: break
        }
        for f in DumlTransport.scanFrames(d) {
            if let i = waiters.firstIndex(where: { $0.match(f) }) {
                waiters.remove(at: i).cont.resume(returning: f)
            }
            onFrame?(f)
        }
    }

    private func sendAck() {
        let acked = DumlTransport.AckWindows.windowCursor(
            stored: windows.ackedData, seen: windows.hasAckedData, fallback: baseSeq)
        let extra = DumlTransport.AckWindows.windowCursor(
            stored: windows.extra, seen: windows.hasExtra, fallback: baseSeq)
        let payload = DumlTransport.ackPayload(
            peerCursor: videoCursor ?? telemetryCursor ?? 0, ackedDataCursor: acked, extraCursor: extra)
        write(DumlTransport.transportHeader(
            pktType: DumlTransport.PktType.ack.rawValue, payloadLen: payload.count,
            sessionId: sessionId, seq: 0) + payload)
    }

    private func startTimers() {
        let ack = DispatchSource.makeTimerSource(queue: .main)
        ack.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25))
        ack.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.sendAck() } }
        ack.resume()
        ackTimer = ack
        // The camera drops the session's registration ~10 s after the last presence frame.
        let keep = DispatchSource.makeTimerSource(queue: .main)
        keep.schedule(deadline: .now() + 1, repeating: 1)
        keep.setEventHandler { [weak self] in
            MainActor.assumeIsolated { _ = self?.send(Commands.appPresenceFrame(seq: 0)) }
        }
        keep.resume()
        keepaliveTimer = keep
    }
}
