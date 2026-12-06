import Foundation
import OpenCineDJI

extension Pocket {
    public typealias DownloadProgress = @Sendable (_ name: String, _ received: UInt64, _ expected: UInt64) -> Void

    /// Copies clips to `directory` over the camera's own Wi-Fi. The camera serves files only on
    /// its access point, so this pairs over Bluetooth, puts the camera back on its access point,
    /// reads that network's name and password, moves this Mac onto it, lists and downloads the
    /// selected clips inside playback, and rejoins the home network (the `pocket-home-wifi`
    /// Keychain item) afterwards, also when a step fails or the task is cancelled. The Mac is
    /// offline in between; `notice` hears about it before the switch.
    public static func download(
        _ selection: DownloadSelection, to directory: URL,
        options: ConnectOptions = ConnectOptions(), network: (any WiFiNetwork)? = nil,
        notice: @escaping Log = { _ in }, progress: DownloadProgress? = nil
    ) async throws -> DownloadReport {
        let home = try HomeWiFi.load()
        let wifi = try network ?? SystemWiFi()
        let switcher = WiFiSwitch(network: wifi, home: home, log: options.log, notice: notice)
        try switcher.preflight()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let ble = BluetoothSession(
            nameFilter: options.nameFilter, pinnedId: pinnedId(options), confirmPin: options.confirmPin,
            log: options.log)
        defer { ble.close() }
        try await ble.connectAndPair(scanSeconds: options.scanSeconds)
        let camera = try await AccessPointRead.run(
            homeSSID: home.ssid, exchange: { try await ble.exchange($0, timeout: $1) }, next: { ble.seq() },
            log: options.log)
        let model = ble.model

        let homeName = Sanitize.text(home.ssid)
        notice("This Mac now leaves \"\(homeName)\" for the camera's Wi-Fi and is offline until the download ends; it rejoins \"\(homeName)\" afterwards, also on error or Ctrl-C.")
        let (files, restored) = try await switcher.run(camera: camera) {
            try await fetchOverAccessPoint(
                selection, to: directory, model: model, log: options.log, progress: progress)
        }
        return DownloadReport(directory: directory.path, files: files, homeRestored: restored)
    }

    private static func fetchOverAccessPoint(
        _ selection: DownloadSelection, to directory: URL, model: CameraModel?,
        log: @escaping Log, progress: DownloadProgress?
    ) async throws -> [DownloadResult] {
        let link = try await accessPointLink(token: model?.pairingToken ?? "osmo", log: log)
        let camera = Pocket(link: link, host: CameraSoftAP.host, model: model)
        defer { camera.close() }
        await camera.awaitStatus(4)
        let targets = try MediaDownload.select(selection, in: try await MediaList.newest(link))
        log("\(targets.count) file(s) selected")
        guard !targets.isEmpty else { return [] }
        let wasInPlayback = camera.status.inPlayback
        if !wasInPlayback { await camera.enterPlayback() }
        let results: Result<[DownloadResult], Error>
        do {
            results = .success(try await MediaDownload.run(targets, to: directory, model: model, progress: progress))
        } catch {
            results = .failure(error)
        }
        if !wasInPlayback { await Task { await camera.exitPlayback() }.value }
        return try results.get()
    }

    /// The datalink at the camera's access point address. The AP can take a few seconds to
    /// accept it after the join; a refused TCP 7001 poke is retried without the poke, as
    /// upstream's datalink falls back to UDP.
    private static func accessPointLink(token: String, log: Log) async throws -> Datalink {
        let deadline = Date().addingTimeInterval(30)
        var pokePort: UInt16? = 7001
        var lastError: Error = DatalinkError.noHandshake
        repeat {
            let link = Datalink(host: CameraSoftAP.host, pairingToken: token, pokePort: pokePort)
            do {
                try await link.open(register: false)
                log("datalink up at the camera's access point")
                return link
            } catch {
                link.close()
                try Task.checkCancellation()
                log("access point datalink: \(error)")
                if case DatalinkError.connect = error { pokePort = pokePort == nil ? 7001 : nil }
                lastError = error
            }
            try await Task.sleep(for: .seconds(1))
        } while Date() < deadline
        throw lastError
    }
}
