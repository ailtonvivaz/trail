/// Where a device stands on the use axis.
public enum DeviceUsageState: String, Codable, Sendable, CaseIterable {
    /// Nobody asked Trail to keep using the device.
    case free
    /// The user asked to use it and its Session is opening, for the first time.
    case opening
    /// The user asked to use it and its Session is ready (virtual: a client holds a long lease).
    case inUse
    /// The user asked to use it, the Session ended or the device went away, and Trail is
    /// reconnecting on its own.
    case reconnecting
    /// The user asked to use it and the Session cannot open for a reason that retrying alone
    /// does not fix (`failureCode`). The request stays until the user stops it or tries again.
    case failed
}

/// The use axis of one device: what the daemon was asked and what its Session does about it.
public struct DeviceUsage: Codable, Sendable, Hashable {
    public let state: DeviceUsageState
    /// Whether the daemon holds a use request for the device (`RuntimeCoordinator.useDevice`).
    /// Memory only: a daemon restart clears it.
    public let requested: Bool
    /// Finite operations (a screenshot, a tap, a wait) running on the device's Session now. They
    /// do not change `state`: a short command never makes the list flash "In Use".
    public let activeOperations: Int
    /// Why `state` is `failed`.
    public let failureCode: TrailErrorCode?
    /// The failure's `reason` detail when it named one: a closed snake_case token a client words
    /// (what happened and what to do), never text.
    public let failureReason: String?

    public init(
        state: DeviceUsageState,
        requested: Bool,
        activeOperations: Int = 0,
        failureCode: TrailErrorCode? = nil,
        failureReason: String? = nil
    ) {
        self.state = state
        self.requested = requested
        self.activeOperations = activeOperations
        self.failureCode = failureCode
        self.failureReason = failureReason
    }

    /// No request, no Session activity.
    public static let free = DeviceUsage(state: .free, requested: false)
}

/// What `SessionSlot` knows that the use axis reads (`SessionSlot.usageFacts()`).
struct SessionUsageFacts: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        case vacant
        case opening
        case ready
        case ending
        case closed
    }

    var phase: Phase
    /// Leases of the ready generation that carry one finite operation.
    var finiteOperations: Int
    /// A client someone runs (CLI, MCP, Desktop) holds a lease on the ready generation that is
    /// not one finite operation: a long hold such as the mirror or an explicit Session.
    var hasClientLease: Bool

    static let vacant = SessionUsageFacts(phase: .vacant, finiteOperations: 0, hasClientLease: false)
}
