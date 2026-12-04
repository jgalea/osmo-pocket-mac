@preconcurrency import CoreBluetooth
import Foundation
import OpenCineDJI

struct Sighting {
    let peripheral: CBPeripheral
    let name: String
    let rssi: Int
    let modelId: Int?
    let model: CameraModel
    let isDji: Bool
}

/// macOS CoreBluetooth central for the DJI DUML pipe: service fff0, notify fff4, write fff5.
/// Follows OpenCine's iOS-only DjiAppleBluetoothLink: GATT order, arm-pairing write, 120 ms
/// write pacing.
@MainActor
final class BleLink: NSObject {
    private var central: CBCentralManager!
    private var stateWaiters: [CheckedContinuation<Void, Never>] = []
    private var onSighting: ((Sighting) -> Void)?
    private var connectCont: CheckedContinuation<Void, Error>?
    private var peripheral: CBPeripheral?
    private var fff4: CBCharacteristic?
    private var fff5: CBCharacteristic?
    private var settled4 = false
    private var settled5 = false
    private var armed = false
    private var assemblers: [CBUUID: DumlNotificationAssembler] = [:]
    private var writeQueue: [Data] = []
    private var writing = false
    private final class Waiter {
        let match: (Duml.Frame) -> Bool
        let cont: CheckedContinuation<Duml.Frame, Error>
        init(_ match: @escaping (Duml.Frame) -> Bool, _ cont: CheckedContinuation<Duml.Frame, Error>) {
            self.match = match; self.cont = cont
        }
    }
    private var waiters: [Waiter] = []

    var onFrame: ((Duml.Frame) -> Void)?
    var onDisconnect: (() -> Void)?

    private let service = CBUUID(string: BleConstants.serviceFFF0)
    private let c4 = CBUUID(string: BleConstants.charFFF4)
    private let c5 = CBUUID(string: BleConstants.charFFF5)

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    var stateSummary: String {
        let auth: String = switch CBManager.authorization {
        case .notDetermined: "notDetermined"
        case .restricted: "restricted"
        case .denied: "denied"
        case .allowedAlways: "allowedAlways"
        @unknown default: "unknown"
        }
        return "state=\(central.state.rawValue) auth=\(auth)"
    }

    func waitPoweredOn(timeout: TimeInterval = 8) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while central.state != .poweredOn {
            if central.state == .unauthorized || CBManager.authorization == .denied {
                throw PocketError.bluetoothUnavailable("permission denied (\(stateSummary))")
            }
            if central.state == .poweredOff { throw PocketError.bluetoothUnavailable("Bluetooth is off") }
            if Date() > deadline { throw PocketError.bluetoothUnavailable(stateSummary) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Scan for `seconds`, calling `found` for each DJI-looking advert (duplicates on so a
    /// later named packet still classifies).
    func scan(seconds: TimeInterval, until: (() -> Bool)? = nil, found: @escaping (Sighting) -> Void) async {
        onSighting = found
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !(until?() ?? false) { try? await Task.sleep(for: .milliseconds(100)) }
        central.stopScan()
        onSighting = nil
    }

    func connect(_ p: CBPeripheral, timeout: TimeInterval = 15) async throws {
        peripheral = p
        p.delegate = self
        fff4 = nil; fff5 = nil; settled4 = false; settled5 = false; armed = false
        assemblers.removeAll(); writeQueue.removeAll(); writing = false
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connectCont = c
            central.connect(p, options: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finishConnect(PocketError.timeout("GATT connect"))
            }
        }
    }

    func disconnect() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
    }

    func disconnectAndWait() async {
        guard let p = peripheral, p.state != .disconnected else { return }
        central.cancelPeripheralConnection(p)
        for _ in 0..<30 where p.state != .disconnected { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func send(_ frame: Duml.Frame) {
        writeQueue.append(Data(Duml.encode(frame)))
        pump()
    }

    /// Send `frame` (optional) and wait for the first inbound frame `match` accepts.
    func request(_ frame: Duml.Frame?, timeout: TimeInterval, label: String,
                 match: @escaping (Duml.Frame) -> Bool) async throws -> Duml.Frame {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Duml.Frame, Error>) in
            let waiter = Waiter(match, c)
            waiters.append(waiter)
            if let frame { send(frame) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, let i = self.waiters.firstIndex(where: { $0 === waiter }) else { return }
                self.waiters.remove(at: i).cont.resume(throwing: PocketError.timeout(label))
            }
        }
    }

    private func pump() {
        guard !writing, !writeQueue.isEmpty, let fff5, let p = peripheral else { return }
        writing = true
        p.writeValue(writeQueue.removeFirst(), for: fff5, type: .withoutResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.writing = false
            self?.pump()
        }
    }

    private func finishConnect(_ error: Error?) {
        guard let c = connectCont else { return }
        connectCont = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    private func deliver(_ frame: Duml.Frame) {
        if let i = waiters.firstIndex(where: { $0.match(frame) }) {
            waiters.remove(at: i).cont.resume(returning: frame)
        }
        onFrame?(frame)
    }
}

extension BleLink: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {}

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData adv: [String: Any], rssi: NSNumber) {
        guard let onSighting else { return }
        let name = (adv[CBAdvertisementDataLocalNameKey] as? String) ?? p.name
        var modelId: Int?
        var isDji = false
        if let mfr = adv[CBAdvertisementDataManufacturerDataKey] as? Data, mfr.count >= 2 {
            let cid = Int(mfr[0]) | (Int(mfr[1]) << 8)
            if BleConstants.isDjiCompanyId(cid) {
                isDji = true
                modelId = BleAdvert.modelId([UInt8](mfr.dropFirst(2)))
            }
        }
        let looksDji = name.map { n in
            ["osmo", "pocket", "dji"].contains { n.lowercased().contains($0) }
        } ?? false
        guard isDji || looksDji else { return }
        let model = CameraModel.resolve(modelId: modelId, name: name,
                                        brand: CameraBrand.of(address: nil, name: name, djiCid: isDji))
        onSighting(Sighting(peripheral: p, name: name ?? "DJI camera", rssi: rssi.intValue,
                            modelId: modelId, model: model, isDji: isDji))
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        p.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        finishConnect(error ?? PocketError.disconnected("connect failed"))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        let reason = error?.localizedDescription ?? "link closed"
        finishConnect(PocketError.disconnected(reason))
        for w in waiters { w.cont.resume(throwing: PocketError.disconnected(reason)) }
        waiters.removeAll()
        onDisconnect?()
    }
}

extension BleLink: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let svc = p.services?.first(where: { $0.uuid == service }) else {
            finishConnect(error ?? PocketError.noService); return
        }
        p.discoverCharacteristics([c4, c5], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor svc: CBService, error: Error?) {
        if let error { finishConnect(error); return }
        for c in svc.characteristics ?? [] {
            if c.uuid == c4 { fff4 = c; p.setNotifyValue(true, for: c) }
            if c.uuid == c5 { fff5 = c; p.setNotifyValue(true, for: c) }
        }
        if fff4 == nil || fff5 == nil { finishConnect(PocketError.noService) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if c.uuid == c4 { settled4 = true }
        if c.uuid == c5 { settled5 = true }
        guard !armed, settled4, settled5, let fff4, fff4.isNotifying else { return }
        armed = true
        // Arm pairing: write 01 00 to fff4 with response, then the pipe is ready.
        p.writeValue(Data([0x01, 0x00]), for: fff4, type: .withResponse)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == c4 { finishConnect(error); pump() }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard let value = c.value, c.uuid == c4 || c.uuid == c5 else { return }
        let frames = assemblers[c.uuid, default: DumlNotificationAssembler()].append([UInt8](value))
        for f in frames { deliver(f) }
    }
}
