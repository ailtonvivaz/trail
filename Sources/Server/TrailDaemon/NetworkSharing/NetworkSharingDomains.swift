import Foundation

/// The hosts that go through this Mac. An entry is a host name, or a pattern where `*` stands for any run of
/// characters (dots included). Without a `*` it is that host only: `example.com` does not cover `a.example.com`.
enum NetworkSharingDomains {
    /// `  https://HML-*.Example.com/path ` becomes `hml-*.example.com`; nil when it is not a host name or pattern
    /// with a dot. The last two labels hold no `*`, so an entry is never a bare top-level domain. A run of `*` is one.
    /// An IP address is refused: the list is names, which this Mac's DNS resolves.
    static func normalized(_ text: String) -> String? {
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = host.range(of: "://") { host = String(host[scheme.upperBound...]) }
        host = String(host.prefix { $0 != "/" && $0 != ":" && $0 != "?" && $0 != "#" })
        while host.hasSuffix(".") { host.removeLast() }
        while host.contains("**") { host = host.replacingOccurrences(of: "**", with: "*") }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, labels.allSatisfy({ isLabel($0, allowing: "*") }),
              !labels.suffix(2).contains(where: { $0.contains("*") }),
              !(labels.last?.allSatisfy(\.isNumber) ?? true)
        else { return nil }
        return host
    }

    /// Whether `host` is a name the entries in `domains` list. Only a plain host name is ever covered, so
    /// what the system would cut at some other byte never matches.
    static func cover(_ host: String, domains: [String]) -> Bool {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        guard isHostName(host) else { return false }
        return domains.contains { matches(host, pattern: $0) }
    }

    /// Glob with `*` only, anchored at both ends: what `shExpMatch` does in the proxy file for these entries, so
    /// the device and this Mac agree on which hosts go through.
    static func matches(_ host: String, pattern: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return host == pattern }
        let first = parts[0], last = parts[parts.count - 1]
        guard host.utf8.count >= first.utf8.count + last.utf8.count, host.hasPrefix(first), host.hasSuffix(last)
        else { return false }
        var rest = Substring(host.dropFirst(first.count).dropLast(last.count))
        for part in parts[1 ..< parts.count - 1] {
            guard let found = rest.range(of: part) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }

    /// Only what a host name can hold, in lowercase. The system cuts a name at some other bytes, so one that
    /// ends in a domain of the list could lead to another server.
    static func isHostName(_ host: String) -> Bool {
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        return name.utf8.count <= 253 && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { isLabel($0) }
    }

    private static func isLabel(_ label: Substring, allowing extra: Character? = nil) -> Bool {
        (1 ... 63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
            && label.utf8.allSatisfy { byte in
                byte == extra?.asciiValue ||
                (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte)
                    || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
            }
    }
}
