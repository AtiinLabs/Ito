import Darwin
import Foundation

/// Pure literal classification. DNS, suffixes and single-label names are not routing authority.
nonisolated enum LocalNetworkClassifier {
    static func permitsInsecureHTTP(host: String) -> Bool {
        let host = unbracketed(host).lowercased()
        if host == "localhost" { return true }
        if let bytes = ipv4(host) { return privateIPv4(bytes) }
        guard let bytes = ipv6(host) else { return false }
        // Mapped IPv6 is classified as the embedded IPv4, not as a seemingly local IPv6 address.
        if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
            return privateIPv4(Array(bytes[12..<16]))
        }
        return (bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1)
            || bytes[0] & 0xfe == 0xfc
            || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
    }

    static func canonicalHost(_ input: String) -> String? {
        let host = unbracketed(input).lowercased()
        guard !host.isEmpty, !host.contains("%"), !host.hasSuffix(".") else { return nil }
        if host.contains(":") {
            guard var bytes = ipv6(host) else { return nil }
            var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let result = bytes.withUnsafeMutableBytes { inet_ntop(AF_INET6, $0.baseAddress, &output, socklen_t(output.count)) }
            guard result != nil else { return nil }
            return String(decoding: output.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        if let bytes = ipv4(host) { return bytes.map(String.init).joined(separator: ".") }
        // Refuse non-canonical numeric address spellings (127.1, octal, hex, integer).
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 0, host.utf8.count <= 253,
              labels.last?.allSatisfy({ $0.isNumber }) != true,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return host
    }

    static func unbracketed(_ host: String) -> String {
        host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    }

    private static func ipv4(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  part.count == 1 || part.first != "0", let value = UInt8(part) else { return nil }
            bytes.append(value)
        }
        return bytes
    }

    private static func ipv6(_ host: String) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard host.withCString({ inet_pton(AF_INET6, $0, &bytes) }) == 1 else { return nil }
        return bytes
    }

    private static func privateIPv4(_ b: [UInt8]) -> Bool {
        b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
    }
}
