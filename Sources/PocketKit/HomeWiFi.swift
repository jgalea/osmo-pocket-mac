import Foundation

/// The home network the camera joins, read from the login Keychain (service `pocket-home-wifi`:
/// account = SSID, secret = password). Never printed or logged; `description` is redacted.
public struct HomeWiFi: CustomStringConvertible, Sendable {
    public static let service = "pocket-home-wifi"

    public let ssid: String
    public let password: String

    public var description: String { "HomeWiFi(ssid: \(ssid.utf8.count) bytes, password: \(password.utf8.count) bytes)" }

    public enum Failure: Error, CustomStringConvertible {
        case missing
        case unreadable(String)
        case invalid(String)

        public var description: String {
            switch self {
            case .missing:
                "no Keychain item with service \(HomeWiFi.service); create it with:\n  security add-generic-password -s \(HomeWiFi.service) -a '<your Wi-Fi name>' -w\n(it prompts for the password, so it never lands in shell history)"
            case .unreadable(let s): "could not read the \(HomeWiFi.service) Keychain item: \(s)"
            case .invalid(let s): "the \(HomeWiFi.service) Keychain item is unusable: \(s)"
            }
        }
    }

    /// Reads through /usr/bin/security, which items made with `security add-generic-password`
    /// already trust, so no Keychain dialog appears. Only the service name is on a command line;
    /// both values come back over a pipe.
    public static func load() throws -> HomeWiFi {
        let attributes = try run(["find-generic-password", "-s", service])
        guard let ssid = parseAccount(attributes) else { throw Failure.invalid("no account (SSID) set") }
        var secret = try run(["find-generic-password", "-s", service, "-w"])
        if secret.hasSuffix("\n") { secret.removeLast() }
        return try HomeWiFi(ssid: ssid, password: secret)
    }

    public init(ssid: String, password: String) throws {
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else { throw Failure.invalid("SSID must be 1-32 bytes") }
        // WPA2/WPA3 passphrases are 8-63 bytes. An empty secret is never sent to the camera.
        guard (8...63).contains(password.utf8.count) else {
            throw Failure.invalid("password is \(password.utf8.count) bytes; a WPA passphrase is 8-63")
        }
        self.ssid = ssid
        self.password = password
    }

    /// The `"acct"<blob>="..."` line of `security find-generic-password` output. Hex-encoded
    /// accounts (`"acct"<blob>=0x...`) are decoded too.
    static func parseAccount(_ output: String) -> String? {
        for line in output.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("\"acct\"<blob>=") else { continue }
            let value = t.dropFirst("\"acct\"<blob>=".count)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                return String(value.dropFirst().dropLast())
            }
            if value.hasPrefix("0x") {
                let hex = value.dropFirst(2).prefix { $0.isHexDigit }
                var bytes: [UInt8] = []
                var i = hex.startIndex
                while let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex), i != hex.endIndex {
                    guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
                    bytes.append(b)
                    i = j
                }
                return String(bytes: bytes, encoding: .utf8)
            }
            return nil
        }
        return nil
    }

    private static func run(_ arguments: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = arguments
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { throw Failure.unreadable("\(error)") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus == 44 { throw Failure.missing }
        guard p.terminationStatus == 0 else { throw Failure.unreadable("security exited \(p.terminationStatus)") }
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalid("not UTF-8") }
        return text
    }
}
