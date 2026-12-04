import Foundation
import OpenCineDJI

/// A DJI Osmo Pocket on the local network, controlled over its Wi-Fi datalink.
@MainActor
public final class Pocket {
    public typealias Log = @MainActor (String) -> Void
    /// Asked with the camera's name and model before an unpinned camera is paired and pinned.
    public typealias ConfirmPin = @MainActor (_ name: String, _ model: String) -> Bool

    public struct ConnectOptions: Sendable {
        public var nameFilter = "pocket"
        public var scanSeconds: TimeInterval = 8
        public var useCache = true
        public var cacheURL = StationCache.defaultURL
        /// Nil refuses to pin a new camera.
        public var confirmPin: ConfirmPin?
        public var log: Log = { _ in }

        public init() {}
    }

    public let host: String
    private let link: Datalink
    private let model: CameraModel?
    private var status = CameraStatus()
    private var actionCounter: UInt32 = 1
    var ackTimeout: TimeInterval = 4
    var confirmTimeout: TimeInterval = 5

    init(link: Datalink, host: String, model: CameraModel?) {
        self.link = link
        self.host = host
        self.model = model
        link.onFrame = { [weak self] f in
            guard let self else { return }
            CameraStatusDecoder.apply(f, to: &status, model: self.model)
        }
        link.completeRegistration(subscriptionKeys: Commands.subscriptionKeys(for: model))
    }

    // MARK: - discover and connect

    /// Scans for DJI cameras over Bluetooth.
    public static func discover(
        seconds: TimeInterval = 6, nameFilter: String? = nil
    ) async throws -> [DiscoveredCamera] {
        try await BluetoothSession.scan(link: BleLink(), seconds: seconds, nameFilter: nameFilter).map {
            DiscoveredCamera(
                name: Sanitize.text($0.name), rssi: $0.rssi, model: Sanitize.text($0.model.name),
                modelId: $0.modelId, id: $0.peripheral.identifier.uuidString, verified: $0.isDji)
        }
    }

    /// Connects to the camera. Tries the cached Wi-Fi address first; when that does not answer
    /// as the same camera, pairs over Bluetooth, puts the camera on the home network if it is
    /// not there already, and finds it with a subnet sweep.
    public static func connect(_ options: ConnectOptions = ConnectOptions()) async throws -> Pocket {
        if options.useCache, let cache = StationCache.load(from: options.cacheURL) {
            options.log("trying last verified address")
            if let pocket = await openCached(cache, log: options.log) { return pocket }
            options.log("last address did not verify; finding the camera again")
        }
        let ble = BluetoothSession(
            nameFilter: options.nameFilter, pinnedId: pinnedId(options), confirmPin: options.confirmPin,
            log: options.log)
        defer { ble.close() }
        let found = try await StationLinker(ble: ble, options: options).open()
        try? StationCache(host: found.host, identity: found.identity, modelId: ble.modelId,
                          peripheralId: ble.pairedId?.uuidString)
            .save(to: options.cacheURL)
        options.log("datalink up, identity verified")
        return Pocket(link: found.link, host: found.host, model: ble.model)
    }

    static func pinnedId(_ options: ConnectOptions) -> UUID? {
        StationCache.load(from: options.cacheURL)?.peripheralId.flatMap(UUID.init(uuidString:))
    }

    static func openCached(
        _ cache: StationCache, port: UInt16 = 9004, pokePort: UInt16? = 7001, log: @escaping Log = { _ in }
    ) async -> Pocket? {
        // A session closed a moment ago keeps the camera busy for about 4 s, so a cached
        // connect waits longer for the handshake than a first connect does.
        let model = CameraModel.resolve(modelId: cache.modelId, name: nil)
        guard let link = await verifiedLink(
            host: cache.host, token: model.pairingToken, port: port, pokePort: pokePort,
            handshakeAttempts: 24, log: log,
            matches: { cache.matches($0) })
        else { return nil }
        return Pocket(link: link, host: cache.host, model: model)
    }

    /// An unregistered datalink to `host`, kept only when its `07/07` reply passes `matches`
    /// (upstream's station identity check).
    static func verifiedLink(
        host: String, token: String, port: UInt16 = 9004, pokePort: UInt16? = 7001,
        handshakeAttempts: Int = 10, log: Log, matches: ([UInt8]) -> Bool
    ) async -> Datalink? {
        let link = Datalink(host: host, pairingToken: token, port: port, pokePort: pokePort)
        do {
            try await link.open(register: false, handshakeAttempts: handshakeAttempts)
            let reply = try await link.request(Commands.getWifiSsid(id: 0), timeout: 6, label: "identity over Wi-Fi")
            if matches(reply.payload) { return link }
            log("\(host) answered but is not this camera")
        } catch {
            log("\(host) did not verify (\(error))")
        }
        link.close()
        return nil
    }

    // MARK: - status

    /// The camera's current state, after waiting up to `timeout` seconds for its first status push.
    public func status(timeout: TimeInterval = 4) async -> CameraSnapshot {
        await awaitStatus(timeout)
        return snapshot
    }

    public var snapshot: CameraSnapshot {
        CameraSnapshot(model: model?.name ?? "DJI camera", host: host, status: status)
    }

    private func awaitStatus(_ seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if status.recordingReported, status.shootingMode >= 0 { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: - recording

    /// Starts a recording and waits for the camera to report it. Refuses to touch a camera that
    /// is already recording or in a photo mode unless `force` is set.
    public func startRecording(force: Bool = false) async throws {
        await awaitStatus(4)
        if !force {
            guard status.recordingReported else {
                throw PocketError.notReady("camera state unknown; pass force to record blind")
            }
            guard !status.isRecording else {
                throw PocketError.notReady("camera is already recording; not touching it")
            }
            guard !status.isPhoto else {
                throw PocketError.notReady("camera is in a photo mode; switch to Video on the camera")
            }
        }
        _ = try? await link.request(Commands.recordStart(seq: 0), timeout: ackTimeout, label: "record start ack")
        guard await wait(confirmTimeout, until: { $0.isRecording }) else {
            throw PocketError.notConfirmed("camera did not report recording after start")
        }
    }

    /// Stops the recording and waits for the camera to report it stopped. Safe on an idle camera.
    public func stopRecording() async throws {
        _ = try? await link.request(Commands.recordStop(seq: 0), timeout: ackTimeout, label: "record stop ack")
        guard await wait(confirmTimeout, until: { !$0.isRecording }) else {
            throw PocketError.notConfirmed("camera still reports recording after stop")
        }
    }

    /// Records for `seconds` and returns the video clips that appeared. The stop is always sent
    /// once a start was attempted on an idle camera.
    @discardableResult
    public func record(seconds: TimeInterval, force: Bool = false) async throws -> [Clip] {
        let before = try? await clips()
        do {
            try await startRecording(force: force)
        } catch PocketError.notConfirmed(let why) {
            try? await stopRecording()
            throw PocketError.notConfirmed(why)
        }
        try? await Task.sleep(for: .seconds(seconds))
        try await stopRecording()
        try? await Task.sleep(for: .seconds(2))
        guard let before, let after = try? await clips() else { return [] }
        let old = Set(before.map(\.key))
        return after.filter { $0.isVideo && !old.contains($0.key) }
    }

    private func wait(_ seconds: TimeInterval, until done: (CameraStatus) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if done(status) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return done(status)
    }

    // MARK: - clips

    /// The newest page of clips from each storage.
    public func clips() async throws -> [Clip] {
        try await MediaList.newest(link).map(Clip.init)
    }

    /// The clips `delete` would remove, resolved against a fresh listing. Throws, changing
    /// nothing, unless every name matches exactly one deletable clip.
    public func clipsToDelete(_ names: [String]) async throws -> [Clip] {
        try DeleteGuard.resolve(names, in: try await MediaList.newest(link)).map(Clip.init)
    }

    /// Deletes the named clips (OpenCine's `0x00/0x28`) inside playback, as the official app does,
    /// then lists again to see which are gone. Every name must pass the delete guard against a
    /// fresh listing before any delete is sent. Refuses while the camera is recording.
    public func delete(_ names: [String]) async throws -> [DeleteResult] {
        await awaitStatus(4)
        guard status.recordingReported, !status.isRecording else {
            throw PocketError.notReady("camera is recording or its state is unknown; not deleting")
        }
        let targets = try DeleteGuard.resolve(names, in: try await MediaList.newest(link))
        let wasInPlayback = status.inPlayback
        if !wasInPlayback { await enterPlayback() }
        var acknowledged: [Bool] = []
        for file in targets {
            let frame = Commands.deleteMedia(handle: file.handle, counter: nextActionCounter())
            let reply = try? await link.request(frame, timeout: 2, label: "delete ack")
            acknowledged.append(reply.map {
                CameraReply.parse($0.payload).isSuccess || $0.payload.starts(with: [0, 0])
            } ?? false)
        }
        if !wasInPlayback { await exitPlayback() }
        try? await Task.sleep(for: .seconds(1))
        let remaining = (try? await MediaList.newest(link)).map { Set($0.map(\.id)) }
        return zip(targets, acknowledged).map { file, acked in
            let clip = Clip(file)
            return DeleteResult(
                name: clip.name, path: clip.path, store: clip.store, acknowledged: acked,
                gone: remaining.map { !$0.contains(file.id) })
        }
    }

    private func nextActionCounter() -> UInt32 {
        let value = actionCounter
        actionCounter &+= 1
        if actionCounter == 0 { actionCounter = 1 }
        return value
    }

    private func enterPlayback() async {
        for _ in 1...3 {
            let reply = try? await link.request(Commands.enterPlayback(seq: 0), timeout: 0.9, label: "playback")
            if reply.map({ CameraReply.parse($0.payload).isSuccess }) == true || status.inPlayback { return }
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    private func exitPlayback() async {
        for _ in 1...MediaLiveResume.maxExitAttempts {
            _ = try? await link.request(Commands.exitPlayback(seq: 0), timeout: 0.9, label: "leave playback")
            if await wait(1, until: { !$0.inPlayback }) { return }
        }
    }

    // MARK: - download

    /// Downloads the named clips over HTTP from the camera's media server (OpenCine's `/v2`
    /// route and storage order) into `directory`. Each file lands atomically, only after its
    /// size matches the listing.
    public func download(
        _ names: [String], to directory: URL,
        progress: (@Sendable (_ name: String, _ received: UInt64, _ expected: UInt64) -> Void)? = nil
    ) async throws -> [DownloadResult] {
        await awaitStatus(2)
        let targets = try ClipMatch.exact(names, in: try await MediaList.newest(link))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var results: [DownloadResult] = []
        for file in targets {
            let name = Sanitize.text(file.filename)
            let destination = directory.appendingPathComponent(name)
            var perFile: MediaDownload.Progress?
            if let progress { perFile = { progress(name, $0, $1) } }
            try await MediaDownload.fetch(
                mediaURLs(for: file), expected: file.sizeBytes, to: destination, progress: perFile)
            results.append(DownloadResult(name: name, file: destination.path, sizeBytes: file.sizeBytes))
        }
        return results
    }

    func mediaURLs(for file: MediaFile) -> [URL] {
        let policy = DJIMediaSourcePolicy(
            model: model, inPlayback: status.inPlayback, internalTotalMB: status.storageTotalMb)
        let first = DJIMediaHTTPSource().resolvedStorage(for: file, singleSDStorage: policy.singleSDStorage ?? false)
        let route = MediaHTTP.Route(host: host, addressing: .storageQuery)
        return [first, first == 0 ? 1 : 0].compactMap {
            MediaHTTP.pathURL(storage: $0, path: MediaHTTP.deliveryPath(file), route: route)
        }
    }

    public func close() { link.close() }

    // MARK: - Wi-Fi helpers

    /// Puts the camera back on its own access point (upstream's `restoreAccessPoint`, 07/48 00)
    /// and drops the cached address.
    public static func restoreWiFi(_ options: ConnectOptions = ConnectOptions()) async throws {
        let ble = BluetoothSession(
            nameFilter: options.nameFilter, pinnedId: pinnedId(options), confirmPin: options.confirmPin,
            log: options.log)
        defer { ble.close() }
        try await ble.connectAndPair(scanSeconds: options.scanSeconds)
        let reply = try await ble.exchange(MulticamCommands.stationMode(false, seq: ble.seq()), timeout: 12)
        guard reply.payload == [0] || reply.payload == [0, 0] else {
            throw PocketError.notConfirmed("camera refused to leave station mode (\(Duml.hex(reply.payload, limit: 8)))")
        }
        StationCache.clear(at: options.cacheURL)
    }

    /// Drops the cached camera address and the pinned camera; the next connect pairs and pins again.
    public static func forgetWiFi(cacheURL: URL = StationCache.defaultURL) {
        StationCache.clear(at: cacheURL)
    }
}
