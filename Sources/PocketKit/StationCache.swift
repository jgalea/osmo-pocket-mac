import CryptoKit
import Foundation

/// Where the camera was last verified on the LAN. Holds the address and a SHA-256 of the camera's
/// `07/07` identity reply, never the identity itself, so a cached address is reused only after the
/// device there proves it is the same camera.
public struct StationCache: Codable, Equatable, Sendable {
    public var host: String
    public var identityHash: String
    /// The advertised model id, so a cached connect can resolve the model without a BLE scan.
    public var modelId: Int?
    /// `CBPeripheral.identifier` of the camera the user confirmed; Wi-Fi credentials go only to it.
    public var peripheralId: String?

    public init(host: String, identity: [UInt8], modelId: Int? = nil, peripheralId: String? = nil) {
        self.host = host
        self.peripheralId = peripheralId
        self.identityHash = Self.hash(identity)
        self.modelId = modelId
    }

    public func matches(_ identity: [UInt8]) -> Bool { Self.hash(identity) == identityHash }

    public static func hash(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/pocket/station.json")
    }

    public static func load(from url: URL = defaultURL) -> StationCache? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(StationCache.self, from: data)
    }

    public func save(to url: URL = defaultURL) throws {
        let dir = url.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temp.path, contents: try JSONEncoder().encode(self),
                            attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        guard rename(temp.path, url.path) == 0 else {
            try? fm.removeItem(at: temp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    public static func clear(at url: URL = defaultURL) {
        try? FileManager.default.removeItem(at: url)
    }
}
