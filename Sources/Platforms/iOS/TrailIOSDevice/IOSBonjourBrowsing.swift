import Dispatch
import dnssd
import Foundation
import Network
import Synchronization
import TrailLogging

/// One `_apple-mobdev2._tcp` advertisement: the service and the TXT values the pair-record match needs.
public struct IOSBonjourAdvertisement: Sendable, Hashable {
    public let name: String
    public let type: String
    public let domain: String
    public let identifier: String
    /// Every TXT value whose key starts with `authTag` (a phone may carry more than one).
    public let authTags: [String]

    public init(name: String, type: String = "_apple-mobdev2._tcp", domain: String = "local.", identifier: String, authTags: [String]) {
        self.name = name
        self.type = type
        self.domain = domain
        self.identifier = identifier
        self.authTags = authTags
    }
}

public enum IOSBonjourBrowserState: Sendable, Equatable {
    case ready
    /// The Local Network permission is denied (or not granted yet): the browser sees nothing.
    case localNetworkDenied
    /// A transient problem (`NWBrowser.State.waiting`): the system keeps the browser and resumes it.
    case failed(String)
    /// The browser stopped for good (`NWBrowser.State.failed`): its stream ends; the owner starts a new one.
    case terminated(String)
}

public enum IOSBonjourBrowserEvent: Sendable, Equatable {
    case added(IOSBonjourAdvertisement)
    case changed(IOSBonjourAdvertisement)
    case removed(name: String)
    case state(IOSBonjourBrowserState)
}

public protocol IOSBonjourBrowsing: Sendable {
    /// Starts browsing; the stream ends after `stop()`.
    func start() -> AsyncStream<IOSBonjourBrowserEvent>
    func stop()
}

public protocol IOSServiceResolving: Sendable {
    /// The IPv4 address of the advertised service, nil when it does not resolve in time.
    func resolveIPv4(of advertisement: IOSBonjourAdvertisement) async -> String?
}

/// `NWBrowser` on `_apple-mobdev2._tcp` with the TXT record. The daemon inherits the Local Network permission of the
/// app that launched it (the Android discovery browses the same way).
public final class IOSNWBonjourBrowser: IOSBonjourBrowsing {
    private static let logger = TrailLogger(.ios, "device-network-browser")
    private let browser = Mutex<NWBrowser?>(nil)
    private let queue = DispatchQueue(label: "app.vivaz.trail.ios-network-browser")

    public init() {}

    public func start() -> AsyncStream<IOSBonjourBrowserEvent> {
        let (stream, continuation) = AsyncStream<IOSBonjourBrowserEvent>.makeStream(bufferingPolicy: .unbounded)
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_apple-mobdev2._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { _, changes in
            for change in changes {
                switch change {
                case let .added(result):
                    if let advertisement = Self.advertisement(from: result) { continuation.yield(.added(advertisement)) }
                case let .changed(old: _, new: result, flags: _):
                    if let advertisement = Self.advertisement(from: result) { continuation.yield(.changed(advertisement)) }
                case let .removed(result):
                    if case let .service(name, _, _, _) = result.endpoint { continuation.yield(.removed(name: name)) }
                default:
                    continue
                }
            }
        }
        browser.stateUpdateHandler = { state in
            Self.logger.debug("network browser state", ["state": .private("\(state)")])
            if let mapped = Self.state(from: state) { continuation.yield(.state(mapped)) }
        }
        continuation.onTermination = { @Sendable _ in browser.cancel() }
        self.browser.withLock { $0 = browser }
        browser.start(queue: queue)
        return stream
    }

    public func stop() {
        browser.withLock { current in
            current?.cancel()
            current = nil
        }
    }

    static func advertisement(from result: NWBrowser.Result) -> IOSBonjourAdvertisement? {
        guard case let .service(name, type, domain, _) = result.endpoint,
              case let .bonjour(record) = result.metadata,
              let identifier = record["identifier"]
        else { return nil }
        let tags = record.dictionary.filter { $0.key.hasPrefix("authTag") }.sorted { $0.key < $1.key }.map(\.value)
        return IOSBonjourAdvertisement(name: name, type: type, domain: domain, identifier: identifier, authTags: tags)
    }

    static func state(from state: NWBrowser.State) -> IOSBonjourBrowserState? {
        switch state {
        case .ready: .ready
        case let .waiting(error):
            isPolicyDenied(error) ? .localNetworkDenied : .failed("\(error)")
        case let .failed(error):
            isPolicyDenied(error) ? .localNetworkDenied : .terminated("\(error)")
        default: nil
        }
    }

    /// `kDNSServiceErr_PolicyDenied`: what the system answers a process without the Local Network permission.
    static func isPolicyDenied(_ error: NWError) -> Bool {
        if case let .dns(code) = error { return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) }
        return false
    }
}

/// Bonjour service -> host name (`DNSServiceResolve`) -> first IPv4 address (`getaddrinfo`). IPv6-only phones are out
/// of scope for now.
public struct IOSDNSServiceResolver: IOSServiceResolving {
    public init() {}

    public func resolveIPv4(of advertisement: IOSBonjourAdvertisement) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.resolveBlocking(
                    name: advertisement.name, type: advertisement.type, domain: advertisement.domain
                ))
            }
        }
    }

    /// Blocking, bounded to 5 s.
    static func resolveBlocking(name: String, type: String, domain: String) -> String? {
        final class Box: @unchecked Sendable { var host: String? }
        let box = Box()
        var ref: DNSServiceRef?
        let callback: DNSServiceResolveReply = { _, _, _, _, _, hosttarget, _, _, _, context in
            guard let context, let hosttarget else { return }
            Unmanaged<Box>.fromOpaque(context).takeUnretainedValue().host = String(cString: hosttarget)
        }
        let context = Unmanaged.passUnretained(box).toOpaque()
        guard DNSServiceResolve(&ref, 0, 0, name, type, domain, callback, context) == kDNSServiceErr_NoError, let ref else {
            return nil
        }
        defer { DNSServiceRefDeallocate(ref) }
        let fd = DNSServiceRefSockFD(ref)
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pollFD, 1, 5000) > 0, DNSServiceProcessResult(ref) == kDNSServiceErr_NoError, let host = box.host else {
            return nil
        }
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0,
                             ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &info) == 0, let first = info else { return nil }
        defer { freeaddrinfo(info) }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard let address = first.pointee.ai_addr?.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { $0.pointee.sin_addr }) else {
            return nil
        }
        var raw = address
        guard inet_ntop(AF_INET, &raw, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
