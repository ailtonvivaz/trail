import Foundation
import Observation
import TrailLogging
import TrailClient

/// Whether the selected traffic can be shaped. The daemon shapes in its proxy, so only a proxy
/// traffic that is intercepting accepts a condition; the JavaScript source (Metro/CDP) only
/// observes the app and an inactive capture has nothing to shape.
enum NetworkConditionAvailability: Hashable, Sendable {
    case available(trafficID: String)
    case requiresProxyCapture
    case javascriptSource

    var trafficID: String? {
        if case let .available(trafficID) = self { trafficID } else { nil }
    }

    init(trafficState: DesktopNetworkTrafficState?, usesJavaScriptSource: Bool) {
        if usesJavaScriptSource {
            self = .javascriptSource
            return
        }
        guard let trafficState,
              trafficState.lifecycle == .intercepting,
              trafficState.source == .proxy,
              let trafficID = trafficState.trafficID,
              !trafficID.isEmpty
        else {
            self = .requiresProxyCapture
            return
        }
        self = .available(trafficID: trafficID)
    }
}

/// The network condition of the current traffic: applied and cleared through the same daemon
/// operation the CLI (`trail network condition`) and the MCP (`trail_network_condition*`) use, and
/// followed by observation topic (`networkCondition`), so a change made anywhere
/// shows here without a read. Nothing is kept locally beyond the daemon's last answer.
@MainActor
@Observable
final class NetworkConditionController {
    /// The condition the daemon reported for `trafficID`; nil until the first read answers.
    private(set) var condition: NetworkCondition?
    private(set) var isPending = false
    private(set) var error: PresentationError?
    private(set) var trafficID: String?

    private let deviceID: String
    private let service: any DesktopNetworkServicing
    private var revision: UInt64 = 0

    init(deviceID: String, service: any DesktopNetworkServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    /// Points the controller at a traffic (nil when none can be shaped) and follows its condition
    /// until the caller's task ends (the section's `.task`). Readings of another traffic (the
    /// device's next one, before the section catches up) are left out.
    func follow(trafficID: String?) async {
        if trafficID != self.trafficID {
            revision &+= 1
            self.trafficID = trafficID
            condition = nil
            error = nil
            isPending = false
        }
        guard let trafficID else { return }
        let observation = await service.observeNetworkCondition(deviceID: deviceID, trafficID: trafficID)
        do {
            for try await observed in observation {
                guard trafficID == self.trafficID else { return }
                switch observed {
                case let .value(.success(reading)):
                    guard reading.trafficID == trafficID else { continue }
                    // A change of this controller in flight owns the condition; its answer lands.
                    guard !isPending else { continue }
                    condition = reading.condition
                    error = nil
                case let .value(.failure(failure)):
                    DesktopLog.tools.debug("Network condition reading unavailable: \(error: failure)")
                    guard !isPending else { continue }
                    error = PresentationError.map(failure)
                case let .stale(failure):
                    DesktopLog.tools.debug("Network condition follow is reconnecting: \(error: failure)")
                case .current, .gap:
                    break
                }
            }
        } catch is CancellationError {
            DesktopLog.tools.debug("Network condition follow cancelled")
        } catch {
            DesktopLog.tools.debug("Network condition follow ended: \(error: error)")
        }
    }

    /// Applies a preset profile. `unlimited` is the daemon's clear, as in the CLI.
    func apply(profile: NetworkConditionProfile) async {
        guard profile != .custom else { return }
        if profile == .unlimited {
            await clear()
            return
        }
        do {
            await apply(try NetworkCondition.preset(profile))
        } catch {
            DesktopLog.tools.debug("Network condition preset rejected: \(profile, privacy: .public)")
            self.error = PresentationError.map(error)
        }
    }

    func apply(_ condition: NetworkCondition) async {
        await run { service, trafficID in
            try await service.applyNetworkCondition(trafficID: trafficID, condition: condition)
        }
    }

    func clear() async {
        await run { service, trafficID in
            try await service.clearNetworkCondition(trafficID: trafficID)
        }
    }

    private func run(
        _ operation: @Sendable (any DesktopNetworkServicing, String) async throws -> NetworkCondition
    ) async {
        guard let trafficID, !isPending else { return }
        revision &+= 1
        let revision = revision
        isPending = true
        defer { if revision == self.revision { isPending = false } }
        do {
            let condition = try await operation(service, trafficID)
            guard revision == self.revision else { return }
            self.condition = condition
            error = nil
        } catch is CancellationError {
            DesktopLog.tools.debug("Network condition change cancelled")
        } catch {
            guard revision == self.revision else { return }
            DesktopLog.tools.debug(
                "Network condition change failed: \(error: error)"
            )
            self.error = PresentationError.map(error)
        }
    }
}
