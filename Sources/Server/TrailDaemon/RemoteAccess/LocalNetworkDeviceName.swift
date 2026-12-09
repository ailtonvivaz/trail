import Foundation
import TrailLogging
#if canImport(dnssd)
import dnssd
#endif

/// iOS 16+ hides the name the person gave their iPhone/iPad from apps, so a pairing request
/// says only "iPhone". The device still announces that name as its mDNS hostname
/// (`iPhone-de-Ada.local.`), which the system resolver does not return for an address: it
/// takes an explicit multicast PTR query for the reverse name, done here with dns_sd.
enum LocalNetworkDeviceName {
    /// The whole budget for the multicast question; well under any pairing timeout.
    static let defaultTimeout: TimeInterval = 1

    private static let logger = TrailLogger(.daemon, "remote-access")

    /// The name the device at `address` announces on the local network, as a display name; nil
    /// when nothing answered in time, the address is not a LAN one, or the answer is not usable.
    static func resolve(
        address: String?,
        sentName: String,
        timeout: TimeInterval = defaultTimeout
    ) async -> String? {
        guard let address, let target = reverseTarget(address) else { return nil }
        #if canImport(dnssd)
        guard let hostname = await MulticastPTRQuery.run(
            name: target.name, interfaceIndex: target.interfaceIndex, timeout: timeout
        ) else {
            logger.debug("No local network name answered", ["address": .private(address)])
            return nil
        }
        return displayName(fromHostname: hostname, sentName: sentName)
        #else
        return nil
        #endif
    }

    /// `iPhone-de-Ada.local.` becomes `iPhone de Ada`. Nil for an empty label or one equal
    /// to what the device already sent.
    static func displayName(fromHostname hostname: String, sentName: String) -> String? {
        var text = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(".") { text.removeLast() }
        if text.lowercased().hasSuffix(".local") { text.removeLast(".local".count) }
        guard let label = text.split(separator: ".", omittingEmptySubsequences: true).first else { return nil }
        let name = label.replacingOccurrences(of: "-", with: " ").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.caseInsensitiveCompare(sentName.trimmingCharacters(in: .whitespaces)) != .orderedSame
        else { return nil }
        return name
    }

    /// The reverse-lookup name and the interface a scope id names (0 = any). Loopback and
    /// unspecified addresses have no device to ask: nil.
    static func reverseTarget(_ address: String) -> (name: String, interfaceIndex: UInt32)? {
        var text = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var interfaceIndex: UInt32 = 0
        if let zone = text.firstIndex(of: "%") {
            let scope = String(text[text.index(after: zone)...])
            interfaceIndex = UInt32(scope) ?? if_nametoindex(scope)
            text = String(text[..<zone])
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            return reverseIPv4(v4).map { ($0, interfaceIndex) }
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }
        if bytes[0 ..< 10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            var mapped = in_addr()
            withUnsafeMutableBytes(of: &mapped) { $0.copyBytes(from: bytes[12 ... 15]) }
            return reverseIPv4(mapped).map { ($0, interfaceIndex) }
        }
        if bytes.allSatisfy({ $0 == 0 }) || bytes[0 ..< 15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return nil }
        let nibbles = bytes.reversed().flatMap { [String($0 & 0xf, radix: 16), String($0 >> 4, radix: 16)] }
        return (nibbles.joined(separator: ".") + ".ip6.arpa.", interfaceIndex)
    }

    private static func reverseIPv4(_ address: in_addr) -> String? {
        let octets = withUnsafeBytes(of: address) { Array($0) }
        guard octets[0] != 127, octets != [0, 0, 0, 0] else { return nil }
        return octets.reversed().map(String.init).joined(separator: ".") + ".in-addr.arpa."
    }
}

#if canImport(dnssd)
/// One multicast PTR question, answered on a private dispatch queue: nothing blocks a caller,
/// the deadline and task cancellation both end it, and it finishes exactly once.
private final class MulticastPTRQuery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "trail.remote.mdns-name")
    private let lock = NSLock()
    private var service: DNSServiceRef?
    private var continuation: CheckedContinuation<String?, Never>?
    private var finished = false

    static func run(name: String, interfaceIndex: UInt32, timeout: TimeInterval) async -> String? {
        let query = MulticastPTRQuery()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                query.start(name: name, interfaceIndex: interfaceIndex, timeout: timeout, continuation: continuation)
            }
        } onCancel: {
            query.finish(nil)
        }
    }

    private func start(
        name: String, interfaceIndex: UInt32, timeout: TimeInterval,
        continuation: CheckedContinuation<String?, Never>
    ) {
        lock.lock()
        if finished { lock.unlock(); continuation.resume(returning: nil); return }
        self.continuation = continuation
        var ref: DNSServiceRef?
        let error = DNSServiceQueryRecord(
            &ref,
            DNSServiceFlags(kDNSServiceFlagsForceMulticast),
            interfaceIndex,
            name,
            UInt16(kDNSServiceType_PTR),
            UInt16(kDNSServiceClass_IN),
            { _, flags, _, errorCode, _, _, _, length, data, _, context in
                guard let context, errorCode == kDNSServiceErr_NoError,
                      flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let data
                else { return }
                let query = Unmanaged<MulticastPTRQuery>.fromOpaque(context).takeUnretainedValue()
                query.finish(MulticastPTRQuery.hostname(from: UnsafeRawBufferPointer(start: data, count: Int(length))))
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        guard error == kDNSServiceErr_NoError, let ref else {
            lock.unlock()
            finish(nil)
            return
        }
        service = ref
        DNSServiceSetDispatchQueue(ref, queue)
        lock.unlock()
        queue.asyncAfter(deadline: .now() + timeout) { [self] in finish(nil) }
    }

    /// Resumes the caller once and releases the service off the callback.
    func finish(_ hostname: String?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        let ref = service
        service = nil
        lock.unlock()
        if let ref { queue.async { DNSServiceRefDeallocate(ref) } }
        continuation?.resume(returning: hostname)
    }

    /// A PTR record's name in DNS wire format (length-prefixed labels, no compression).
    fileprivate static func hostname(from data: UnsafeRawBufferPointer) -> String? {
        var labels: [String] = []
        var index = 0
        while index < data.count {
            let length = Int(data[index])
            if length == 0 || length & 0xC0 != 0 { break }
            guard index + 1 + length <= data.count else { return nil }
            labels.append(String(decoding: data[(index + 1) ..< (index + 1 + length)], as: UTF8.self))
            index += 1 + length
        }
        return labels.isEmpty ? nil : labels.joined(separator: ".")
    }
}
#endif
