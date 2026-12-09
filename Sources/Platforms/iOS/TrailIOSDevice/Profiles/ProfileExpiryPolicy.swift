import Foundation
import TrailRuntime

/// When a profile is "expiring" for the doctor and the device diagnostic. The 2-day threshold is the
/// plan's value, still to confirm with the owner (free accounts last 7 days).
public struct ProfileExpiryPolicy: Sendable, Hashable {
    public static let `default` = ProfileExpiryPolicy(warnWithin: 2 * 24 * 3600)

    public let warnWithin: TimeInterval

    public init(warnWithin: TimeInterval) {
        self.warnWithin = warnWithin
    }

    public enum Status: Sendable, Hashable {
        case valid
        case expiring(remaining: TimeInterval)
        case expired
    }

    public func status(of profile: ProvisioningProfile, at now: Date) -> Status {
        let remaining = profile.remaining(at: now)
        if remaining <= 0 { return .expired }
        if remaining <= warnWithin { return .expiring(remaining: remaining) }
        return .valid
    }

    /// The diagnostic for a profile, nil when it is valid.
    public func diagnostic(for profile: ProvisioningProfile, at now: Date) -> SafeDiagnostic? {
        let fields = [
            DiagnosticField(key: "profileName", value: profile.name),
            DiagnosticField(key: "expiresAt", value: ISO8601DateFormatter().string(from: profile.expirationDate)),
        ]
        switch status(of: profile, at: now) {
        case .valid:
            return nil
        case let .expiring(remaining):
            let days = max(0, Int((remaining / 86400).rounded(.down)))
            return PhysicalDeviceDiagnostic.profileExpiring.diagnostic(
                fields: fields + [DiagnosticField(key: "daysRemaining", value: String(days))]
            )
        case .expired:
            return PhysicalDeviceDiagnostic.profileExpired.diagnostic(fields: fields)
        }
    }

    /// The worst diagnostic among the profiles that cover `udid` and sign development builds (`misagent`
    /// lists every profile on the device, including other teams' and long-valid ones). Nil when none covers it
    /// or when at least one covering profile is valid and far from expiry.
    public func deviceDiagnostic(
        profiles: [ProvisioningProfile],
        udid: String,
        at now: Date
    ) -> SafeDiagnostic? {
        let covering = profiles.filter { $0.getTaskAllow && $0.covers(udid: udid) }
        guard !covering.isEmpty else { return nil }
        if covering.contains(where: { status(of: $0, at: now) == .valid }) { return nil }
        // Every covering profile is expiring or expired: report the one that lasts longest.
        guard let best = covering.max(by: { $0.expirationDate < $1.expirationDate }) else { return nil }
        return diagnostic(for: best, at: now)
    }
}
