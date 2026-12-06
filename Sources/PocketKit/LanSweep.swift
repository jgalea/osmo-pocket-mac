import Darwin
import Foundation
import Network
import OpenCineDJI

/// Finds hosts on this Mac's own Wi-Fi/Ethernet subnet that answer TCP 7001, the DJI datalink
/// poke port. Candidates only: the caller proves identity over the datalink. A port of
/// OpenCine's iOS `DjiAppleNetworkDiscovery`, minus the iOS interface pinning.
public enum LanSweep {
    public struct Interface: Sendable {
        public let name: String
        public let address: String
        public let netmask: String
    }

    /// The Mac's primary LAN interface: en* with a non-link-local IPv4, en0 first.
    public static func primaryInterface() -> Interface? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var found: [Interface] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let mask = ifa.ifa_netmask,
                  ifa.ifa_flags & UInt32(IFF_UP) != 0, ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0
            else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let a = dotted(addr), m = dotted(mask)
            guard !a.hasPrefix("169.254.") else { continue }
            found.append(Interface(name: name, address: a, netmask: m))
        }
        return found.first { $0.name == "en0" } ?? found.first
    }

    /// Every IPv4 address on the interface named `interface`.
    public static func ipv4Addresses(interface: String) -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { p in
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.ifa_name) == interface
            else { return nil }
            return dotted(addr)
        }
    }

    private static func dotted(_ sa: UnsafeMutablePointer<sockaddr>) -> String {
        sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
            var a = sin.pointee.sin_addr
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
            return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    /// Every host on `iface`'s subnet answering TCP 7001, 64 probes at a time.
    public static func candidates(on iface: Interface, port: UInt16 = 7001) async -> [String] {
        guard let hosts = MulticamDiscovery.hosts(address: iface.address, mask: iface.netmask) else { return [] }
        var found: [String] = []
        for start in stride(from: 0, to: hosts.count, by: 64) {
            let batch = Array(hosts[start..<min(start + 64, hosts.count)])
            let hits = await withTaskGroup(of: String?.self) { group in
                for host in batch { group.addTask { await probe(host, port: port) ? host : nil } }
                var out: [String] = []
                for await hit in group { if let hit { out.append(hit) } }
                return out
            }
            found += hits
        }
        return found
    }

    /// Whether `host` accepts a TCP connection on `port` within 0.8 s. Sends nothing.
    public static func probe(_ host: String, port: UInt16 = 7001, timeout: TimeInterval = 0.8) async -> Bool {
        let conn = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
        conn.start(queue: .global(qos: .utility))
        defer { conn.cancel() }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            switch conn.state {
            case .ready: return true
            case .failed, .cancelled: return false
            default: break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}
