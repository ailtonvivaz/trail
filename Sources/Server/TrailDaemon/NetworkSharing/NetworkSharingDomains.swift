import Foundation

/// The domains that go through this Mac. A domain covers its subdomains.
enum NetworkSharingDomains {
    /// `  https://HML.Example.com/path ` becomes `hml.example.com`; nil when it is not a host name with a dot.
    /// An IP address is refused: the list is names, which this Mac's DNS resolves.
    static func normalized(_ text: String) -> String? {
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = host.range(of: "://") { host = String(host[scheme.upperBound...]) }
        host = String(host.prefix { $0 != "/" && $0 != ":" && $0 != "?" && $0 != "#" })
        if host.hasPrefix("*.") { host.removeFirst(2) }
        while host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, labels.allSatisfy(isLabel),
              !(labels.last?.allSatisfy(\.isNumber) ?? true)
        else { return nil }
        return host
    }

    static func cover(_ host: String, domains: [String]) -> Bool {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Only what a host name can hold, in lowercase. The system cuts a name at some other bytes, so one that
    /// ends in a domain of the list could lead to another server.
    static func isHostName(_ host: String) -> Bool {
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        return name.utf8.count <= 253 && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(isLabel)
    }

    private static func isLabel(_ label: Substring) -> Bool {
        (1 ... 63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
            && label.utf8.allSatisfy { byte in
                (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte)
                    || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
            }
    }
}
