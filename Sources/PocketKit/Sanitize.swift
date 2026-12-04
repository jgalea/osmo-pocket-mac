import Foundation

/// Camera and advert strings are attacker-controlled. Everything the library hands back is
/// reduced to printable ASCII so a crafted name can't inject terminal escape sequences.
public enum Sanitize {
    public static func text(_ s: String, limit: Int = 128) -> String {
        let scalars = s.unicodeScalars.prefix(limit).map { (0x20...0x7E).contains($0.value) ? $0 : "?" }
        return String(String.UnicodeScalarView(scalars))
    }
}
