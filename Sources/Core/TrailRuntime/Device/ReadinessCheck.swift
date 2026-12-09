public enum ReadinessCheckStatus: String, Codable, Sendable, CaseIterable {
    case passed
    /// Does not stop use, but something works worse (or not at all) until the user acts.
    case attention
    /// Stops use until the user acts.
    case blocked
    /// The check could not be read; the cause is in the debug log.
    case unknown
}

/// One read-only check of the Doctor.
///
/// `diagnostic` is required unless the check `passed`: a passed check may still carry one for its
/// fields (for example the adb server version), but never needs it.
public struct ReadinessCheck: Codable, Sendable, Hashable {
    /// Stable identifier of what was checked, e.g. `adb_server`.
    public let code: String
    public let status: ReadinessCheckStatus
    public let diagnostic: SafeDiagnostic?

    public init(code: String, status: ReadinessCheckStatus, diagnostic: SafeDiagnostic? = nil) throws {
        guard !code.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "A readiness check code must not be empty."
            )
        }
        guard status == .passed || diagnostic != nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "A readiness check that did not pass requires a diagnostic.",
                details: [.init(key: "check", value: code)]
            )
        }
        self.code = code
        self.status = status
        self.diagnostic = diagnostic
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            code: container.decode(String.self, forKey: .code),
            status: container.decode(ReadinessCheckStatus.self, forKey: .status),
            diagnostic: container.decodeIfPresent(SafeDiagnostic.self, forKey: .diagnostic)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case code, status, diagnostic
    }

    /// A check that passed, optionally carrying what it read as diagnostic fields.
    public static func passed(_ code: String, diagnostic: SafeDiagnostic? = nil) throws -> Self {
        try Self(code: code, status: .passed, diagnostic: diagnostic)
    }

    /// Whether the user has something to act on.
    public var needsAttention: Bool { status != .passed }
}

/// The Doctor's view of one physical device the adapter lists.
public struct PhysicalDeviceReadiness: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let name: String
    public let checks: [ReadinessCheck]

    public init(deviceID: DeviceID, name: String, checks: [ReadinessCheck]) {
        self.deviceID = deviceID
        self.name = name
        self.checks = checks
    }
}
