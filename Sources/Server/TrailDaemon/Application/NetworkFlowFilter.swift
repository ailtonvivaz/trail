import Foundation
import TrailRuntime
import TrailTools

/// Narrows a traffic's retained flows before the recency `limit` is applied.
///
/// Telemetry can fill the bounded ring with identical POSTs and push the one API call a person
/// asked about out of the last N flows; filtering the whole ring daemon-side is what lets the
/// query find it. All given criteria must match (AND).
///
/// - `host`: case-insensitive substring of the URL host.
/// - `method`: case-insensitive exact HTTP method.
/// - `status`: an exact code (`404`) or a class (`4xx`); a flow without a response never matches.
/// - `route`: case-sensitive substring of the URL path.
struct NetworkFlowFilter: Sendable, Equatable {
    let host: String?
    let method: String?
    let statusRange: ClosedRange<Int>?
    let route: String?

    static let none = NetworkFlowFilter(host: nil, method: nil, statusRange: nil, route: nil)

    var isEmpty: Bool { self == .none }

    init(host: String?, method: String?, statusRange: ClosedRange<Int>?, route: String?) {
        self.host = host
        self.method = method
        self.statusRange = statusRange
        self.route = route
    }

    init(host: String?, method: String?, status: String?, route: String?) throws {
        self.host = try Self.nonEmpty(host, field: "host")
        self.method = try Self.nonEmpty(method, field: "method")
        self.route = try Self.nonEmpty(route, field: "route")
        statusRange = try status.map(Self.parseStatus)
    }

    /// `404` -> 404...404, `4xx` -> 400...499.
    static func parseStatus(_ value: String) throws -> ClosedRange<Int> {
        let characters = Array(value.lowercased())
        if characters.count == 3, let digit = characters[0].wholeNumberValue, (1 ... 5).contains(digit) {
            if characters[1] == "x", characters[2] == "x" { return digit * 100 ... digit * 100 + 99 }
            if let code = Int(value), (100 ... 599).contains(code) { return code ... code }
        }
        throw TrailError(
            code: .invalidArgument,
            message: "The Network status filter must be a code such as 404 or a class such as 4xx.",
            details: [.init(key: "field", value: "status")]
        )
    }

    private static func nonEmpty(_ value: String?, field: String) throws -> String? {
        guard let value else { return nil }
        guard !value.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Network \(field) filter must not be empty.",
                details: [.init(key: "field", value: field)]
            )
        }
        return value
    }

    /// Whether one flow (all its events) satisfies every given criterion.
    func matches(events: [NetworkEvent]) -> Bool {
        let request = events.first { $0.kind == .request }
        let response = events.last { $0.kind == .response }
        if let method {
            guard let observed = request?.method, observed.caseInsensitiveCompare(method) == .orderedSame
            else { return false }
        }
        if let statusRange {
            guard let status = response?.status, statusRange.contains(status) else { return false }
        }
        if host != nil || route != nil {
            guard let raw = request?.url, let components = URLComponents(string: raw) else { return false }
            if let host {
                guard let observed = components.host,
                      observed.range(of: host, options: .caseInsensitive) != nil
                else { return false }
            }
            if let route, !components.path.contains(route) { return false }
        }
        return true
    }
}
