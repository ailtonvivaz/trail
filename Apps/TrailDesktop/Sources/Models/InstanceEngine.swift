import Foundation
import TrailClient

/// The optional engine that opens app instances of a platform (appsim on iOS, apksim on Android), as
/// the daemon reports it in the platform's setup entry. It needs no simulator, emulator or SDK.
struct InstanceEngine: Equatable {
    static let component = "app-instance"

    enum State: Equatable {
        /// There is no package Trail can install.
        case unavailable
        case missing
        /// A copy Trail cannot use: an older version, or this one with something missing.
        case outdated
        case damaged
        /// `removable`: Trail installed it. A copy configured by the person is not Trail's to remove.
        case installed(removable: Bool)
        case installing
        case updating
        case removing
        case cancelling
        case failed(TrailPlatformSetupFailureClass)
    }

    let platform: DevicePlatform
    let state: State
    let distribution: TrailComponentDistribution?

    /// Nil when this Mac cannot run the platform's engine at all.
    init?(entry: TrailPlatformSetupEntry?) {
        guard let entry, let fact = entry.components.first(where: { $0.id == Self.component }) else { return nil }
        let job = Self.job(of: entry)
        platform = entry.platform
        distribution = fact.distribution
        let isOld = fact.version != nil && fact.version != fact.distribution?.version
        if let job, job.outcome == nil {
            if job.phase == .cancelling {
                state = .cancelling
            } else if job.steps == [.remove] {
                state = .removing
            } else {
                state = isOld ? .updating : .installing
            }
        } else if fact.installed {
            state = .installed(removable: fact.distribution?.managed == true)
        } else if fact.distribution == nil {
            state = .unavailable
        } else if case let .failed(failure)? = job?.outcome, job?.steps != [.remove] {
            state = .failed(failure)
        } else if fact.version == nil {
            state = .missing
        } else {
            state = isOld ? .outdated : .damaged
        }
    }

    /// The last job that installed or removed the engine. It runs beside the platform's own.
    static func job(of entry: TrailPlatformSetupEntry) -> TrailPlatformSetupJob? {
        entry.componentJobs.first { $0.component == component }
    }

    /// The product's name, never translated.
    var name: String {
        switch platform {
        case .ios: "appsim"
        case .android: "apksim"
        }
    }

    /// `owner/project` of the release the package comes from.
    var repository: String? {
        guard let source = distribution.flatMap({ URL(string: $0.source) }) else { return nil }
        let parts = source.pathComponents.filter { $0 != "/" }
        return parts.count < 2 ? nil : parts.prefix(2).joined(separator: "/")
    }

    var isInstalled: Bool {
        if case .installed = state { true } else { false }
    }

    /// Being installed or updated now.
    var isArriving: Bool { state == .installing || state == .updating }

    /// The person can open app instances, now or when the running installation ends.
    var hasStarted: Bool { isInstalled || isArriving }
}
