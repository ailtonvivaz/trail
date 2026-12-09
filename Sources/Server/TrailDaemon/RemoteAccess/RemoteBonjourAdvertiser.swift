import Foundation
import TrailLogging
#if canImport(dnssd)
import dnssd
#endif

/// Announces the remote listener on the local network as `_trail._tcp`, so Trail Remote finds
/// this Mac without typing an address. Only while the listener is up: off means invisible.
///
/// macOS answers a registration with `kDNSServiceErr_PolicyDenied` when Trail has no Local Network
/// permission (the person denied it, or turned it off later in System Settings). That is
/// `localNetworkDenied`; the announcement is tried again every `deniedRetryInterval` until it
/// registers (the permission was given back) or is withdrawn.
///
/// The TXT record carries what the app needs to tell Macs apart and to check the QR it scans
/// against the Mac it found, never a secret:
/// - `id`: the daemon ID;
/// - `fp`: the first 8 bytes of the CA fingerprint (16 hex characters);
/// - `pv`: the daemon's protocol version;
/// - `np`: `1` while this Mac accepts a nearby pairing request now (an approver is present and
///   nearby pairing is not paused), else `0`; the app hides "Pair" on `0`. A hint, not a gate: the
///   daemon decides again when the request arrives.
final class RemoteBonjourAdvertiser: @unchecked Sendable {
    static let serviceType = "_trail._tcp"

    struct Announcement: Equatable, Sendable {
        let name: String
        let port: Int
        let daemonID: String
        let fingerprint: String
        let protocolVersion: String
        var nearbyPairing = false

        /// The TXT record's keys and values, in a stable order.
        var txtEntries: [(key: String, value: String)] {
            [
                ("id", daemonID),
                ("fp", String(fingerprint.prefix(16))),
                ("pv", protocolVersion),
                ("np", nearbyPairing ? "1" : "0"),
            ]
        }
    }

    private let logger: TrailLogger
    private let queue = DispatchQueue(label: "dev.trail.daemon.remote-access.bonjour")
    private let deniedRetryInterval: DispatchTimeInterval
    /// What the registration reply reports, read from any thread; replies reach it on `queue`.
    private let replies: Replies
    /// `replies` as the registration's context: retained once and never released, since a reply
    /// already queued when a reference is deallocated may still run and must find the object (one
    /// small object per advertiser; retaining per registration grew the count on every retry).
    private let replyContext: UnsafeMutableRawPointer
    #if canImport(dnssd)
    /// Only touched on `queue`.
    private var reference: DNSServiceRef?
    /// The live announcement, re-registered after a denial. Only touched on `queue`.
    private var current: Announcement?
    /// Bumped by each registration and withdrawal, so a scheduled retry of an older one does nothing.
    /// Only touched on `queue`.
    private var generation = 0
    #endif

    init(logger: TrailLogger, deniedRetryInterval: DispatchTimeInterval = .seconds(10)) {
        self.logger = logger
        self.deniedRetryInterval = deniedRetryInterval
        replies = Replies(logger: logger)
        replyContext = Unmanaged.passRetained(replies).toOpaque()
    }

    deinit {
        #if canImport(dnssd)
        if let reference { DNSServiceRefDeallocate(reference) }
        #endif
    }

    /// Whether macOS refused the announcement for lack of Local Network permission. `false` while
    /// nothing is announced.
    var localNetworkDenied: Bool { replies.denied }

    /// Registers the service, replacing an earlier announcement.
    func advertise(_ announcement: Announcement) {
        #if canImport(dnssd)
        queue.sync {
            deregisterLocked()
            current = announcement
            registerLocked(announcement)
        }
        #else
        logger.debug("Bonjour is unavailable on this platform; the remote listener is not announced")
        #endif
    }

    #if canImport(dnssd)
    /// Registers `announcement`; on `queue`, with no live reference.
    private func registerLocked(_ announcement: Announcement) {
        generation += 1
        let registration = generation
        guard let port = UInt16(exactly: announcement.port) else {
            logger.error("Remote listener port does not fit a Bonjour announcement", ["port": .public(announcement.port)])
            return
        }
        let txt = Self.txtRecord(announcement.txtEntries)
        var created: DNSServiceRef?
        let context = replyContext
        let error = txt.withUnsafeBytes { bytes in
            DNSServiceRegister(
                &created,
                0,
                0,
                announcement.name,
                Self.serviceType,
                nil,
                nil,
                port.bigEndian,
                UInt16(bytes.count),
                bytes.baseAddress,
                Self.registerReply,
                context
            )
        }
        if error == kDNSServiceErr_PolicyDenied {
            replies.received(error, name: announcement.name)
            retryAfterDenialLocked(registration)
            return
        }
        guard error == kDNSServiceErr_NoError, let created else {
            logger.error("Bonjour announcement of the remote listener failed", ["dnssd.error": .public(error)])
            return
        }
        let attached = DNSServiceSetDispatchQueue(created, queue)
        guard attached == kDNSServiceErr_NoError else {
            logger.error("Bonjour announcement could not attach to its queue", ["dnssd.error": .public(attached)])
            DNSServiceRefDeallocate(created)
            return
        }
        reference = created
        replies.onDenied = { [weak self] in self?.retryAfterDenialLocked(registration) }
        logger.info("Remote listener announced on Bonjour", ["port": .public(announcement.port)])
    }

    /// After a denial, registers again later: macOS keeps refusing until the person gives the
    /// permission back, and says nothing when they do.
    private func retryAfterDenialLocked(_ registration: Int) {
        queue.asyncAfter(deadline: .now() + deniedRetryInterval) { [weak self] in
            guard let self, self.generation == registration, let announcement = self.current else { return }
            self.logger.debug("Retrying the remote listener's Bonjour announcement after a Local Network denial")
            self.deregisterReferenceLocked()
            self.registerLocked(announcement)
        }
    }
    #endif

    /// Replaces the TXT record of the live announcement (the name and port stay).
    func update(_ announcement: Announcement) {
        #if canImport(dnssd)
        queue.sync {
            if current != nil { current = announcement }
            guard let reference else { return }
            let txt = Self.txtRecord(announcement.txtEntries)
            let error = txt.withUnsafeBytes { bytes in
                DNSServiceUpdateRecord(reference, nil, 0, UInt16(bytes.count), bytes.baseAddress, 0)
            }
            if error != kDNSServiceErr_NoError {
                logger.error("Bonjour TXT update of the remote listener failed", ["dnssd.error": .public(error)])
            }
        }
        #endif
    }

    /// Withdraws the announcement, if any.
    func withdraw() {
        #if canImport(dnssd)
        queue.sync { deregisterLocked() }
        #endif
    }

    /// The TXT record wire format: each entry is a length byte and `key=value` (RFC 6763 §6).
    static func txtRecord(_ entries: [(key: String, value: String)]) -> [UInt8] {
        var bytes: [UInt8] = []
        for entry in entries {
            let item = Array("\(entry.key)=\(entry.value)".utf8.prefix(255))
            bytes.append(UInt8(item.count))
            bytes.append(contentsOf: item)
        }
        return bytes
    }

    // MARK: - Private

    #if canImport(dnssd)
    /// Withdraws the announcement for good (off, or replaced): no retry, no denial left.
    private func deregisterLocked() {
        generation += 1
        current = nil
        replies.reset()
        guard reference != nil else { return }
        deregisterReferenceLocked()
        logger.debug("Remote listener Bonjour announcement withdrawn")
    }

    private func deregisterReferenceLocked() {
        guard let reference else { return }
        DNSServiceRefDeallocate(reference)
        self.reference = nil
    }

    /// Name conflicts are renamed by mDNSResponder itself. A success clears a denial; a denial is
    /// recorded and retried; any other failure is logged.
    private static let registerReply: DNSServiceRegisterReply = { _, _, errorCode, name, _, _, context in
        guard let context else { return }
        Unmanaged<Replies>.fromOpaque(context).takeUnretainedValue()
            .received(errorCode, name: name.map { String(cString: $0) } ?? "")
    }
    #endif

    /// The registration replies' outcome. `received` runs on the advertiser's queue; `denied` is
    /// read from anywhere.
    final class Replies: @unchecked Sendable {
        private let logger: TrailLogger
        private let lock = NSLock()
        private var deniedValue = false
        /// Set on the queue with each registration; runs on the queue.
        var onDenied: (() -> Void)?

        init(logger: TrailLogger) {
            self.logger = logger
        }

        var denied: Bool { lock.withLock { deniedValue } }

        func reset() {
            onDenied = nil
            lock.withLock { deniedValue = false }
        }

        func received(_ errorCode: Int32, name: String) {
            #if canImport(dnssd)
            switch errorCode {
            case Int32(kDNSServiceErr_NoError):
                let was = lock.withLock { () -> Bool in
                    defer { deniedValue = false }
                    return deniedValue
                }
                if was { logger.notice("Remote listener announced on Bonjour again: Local Network permission is back") }
            case Int32(kDNSServiceErr_PolicyDenied):
                let first = lock.withLock { () -> Bool in
                    defer { deniedValue = true }
                    return !deniedValue
                }
                if first {
                    logger.notice("macOS denied Local Network to the remote listener's Bonjour announcement")
                }
                onDenied?()
            default:
                logger.error(
                    "Bonjour reported an error for the remote listener",
                    ["dnssd.error": .public(errorCode), "name": .private(name)]
                )
            }
            #endif
        }
    }
}
