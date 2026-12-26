import Foundation
import Synchronization

/// Whether the person compared the code on this device and said it matches. Numeric comparison is
/// two-sided: the Mac's owner allows, and the person holding the device confirms the same code.
/// A reference type so the pairing task and the view that holds the button share it.
public final class TrailRemotePairingConfirmation: Sendable {
    private let confirmedState = Mutex(false)

    public init() {}

    public var isConfirmed: Bool { confirmedState.withLock { $0 } }

    public func confirm() { confirmedState.withLock { $0 = true } }
}

/// The two ways the Mac ends a pairing without allowing it.
public enum TrailRemotePairingEnd: Error, Equatable, Sendable {
    case refused
    case expired
}

/// Waits for both halves of a code-compared pairing: the Mac reporting `allowed` and the person
/// confirming on this device, in either order. What the Mac issued is handed back only when both
/// are true, so a Mac that says `allowed` at once (a fake one) is held until the person has
/// compared the codes.
public enum TrailRemotePairingDecision {
    public struct Allowed: Sendable, Equatable {
        public let certificateDER: Data
        public let clientID: String
    }

    /// - Parameters:
    ///   - read: one read of the request (`readRemotePairing`).
    ///   - confirmation: the person's answer on this device; nil when no comparison applies (a QR).
    ///   - onShown: called once, the first time a read says the Mac put its approval in front of
    ///     its person (`shown`; absent counts as shown). The
    ///     device shows its six-digit code from here on, never before: the person must see the
    ///     Mac's prompt first. Also called if the Mac allowed before saying so.
    ///   - pollInterval: between reads.
    ///   - confirmationInterval: between looks at `confirmation` once the Mac allowed.
    ///   - silenceLimit: how long reads may keep failing before giving up.
    public static func wait(
        read: @Sendable () async throws -> TrailRemotePairingOutcome,
        confirmation: TrailRemotePairingConfirmation?,
        onShown: (@Sendable () async -> Void)? = nil,
        pollInterval: Duration = .seconds(1),
        confirmationInterval: Duration = .milliseconds(200),
        silenceLimit: TimeInterval = 60
    ) async throws -> Allowed {
        var silentSince: Date?
        var allowed: Allowed?
        var announcedShown = false
        while true {
            if let allowed {
                if confirmation?.isConfirmed ?? true { return allowed }
                try await Task.sleep(for: confirmationInterval)
                continue
            }
            let outcome: TrailRemotePairingOutcome
            do {
                outcome = try await read()
                silentSince = nil
            } catch let error as TrailClientError
                where [.forbidden, .unauthenticated, .invalidArgument, .targetNotFound].contains(error.code) {
                // The Mac answered and does not know this request (or refuses it): it is over.
                if error.code == .targetNotFound { throw TrailRemotePairingEnd.expired }
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A read can fail for a moment (the macOS firewall holds new connections to
                // traild until someone allows it, a Wi-Fi hiccup): keep waiting through that.
                let since = silentSince ?? Date()
                silentSince = since
                if Date().timeIntervalSince(since) > silenceLimit { throw error }
                try await Task.sleep(for: pollInterval)
                continue
            }
            if !announcedShown, outcome.shown || outcome.state == .allowed {
                announcedShown = true
                await onShown?()
            }
            switch outcome.state {
            case .awaitingReveal, .pending:
                try await Task.sleep(for: pollInterval)
            case .allowed:
                guard let certificate = outcome.certificateDER, let clientID = outcome.clientID else {
                    throw TrailClientError(code: .protocolMismatch, message: "The computer approved pairing without returning a certificate.")
                }
                allowed = Allowed(certificateDER: certificate, clientID: clientID)
            case .refused:
                throw TrailRemotePairingEnd.refused
            case .expired:
                throw TrailRemotePairingEnd.expired
            }
        }
    }
}

#if canImport(Security)
import Security

extension TrailRemotePairingRequestBuilder {
    /// Whether `certificateDER` certifies exactly the key in `subjectPublicKeyInfoDER` (this
    /// device's key). A Mac that issues a certificate for another key is not the Mac the person
    /// compared codes with.
    public static func certificate(_ certificateDER: Data, certifies subjectPublicKeyInfoDER: Data) -> Bool {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData),
              let key = SecCertificateCopyKey(certificate),
              let x963 = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              x963.count == 65
        else { return false }
        // P-256 SubjectPublicKeyInfo ends with the uncompressed point.
        return subjectPublicKeyInfoDER.suffix(x963.count) == x963
    }
}
#endif
