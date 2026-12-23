import Foundation
import TrailInstallation

public struct TrailClientConfiguration: Sendable, Hashable {
    public let dataDirectory: URL
    public var logsDirectory: URL { TrailPaths(dataHome: dataDirectory).logs }
    public let daemonExecutable: URL?
    public let ensureTimeoutNanoseconds: UInt64

    public init(
        dataDirectory: URL,
        daemonExecutable: URL? = nil,
        ensureTimeoutNanoseconds: UInt64 = 15_000_000_000,
    ) {
        self.dataDirectory = dataDirectory.standardizedFileURL
        self.daemonExecutable = daemonExecutable?.standardizedFileURL
        self.ensureTimeoutNanoseconds = ensureTimeoutNanoseconds
    }

    public static func developmentDefault(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = TrailUserHome.directory,
    ) -> TrailClientConfiguration {
        let daemonExecutable = environment["TRAIL_DAEMON_EXECUTABLE"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0)
        }
        // A release build shares one folder; a development build gets the folder of the traild it
        // starts, so builds from different worktrees never meet the same daemon.
        let dataDirectory = TrailDataHome.resolve(
            environment: environment,
            homeDirectory: homeDirectory,
            daemonExecutable: TrailDaemonExecutable.resolve(configured: daemonExecutable)
        )
        return TrailClientConfiguration(
            dataDirectory: dataDirectory,
            daemonExecutable: daemonExecutable,
        )
    }
}

protocol TrailClientDaemonLifecycle: Sendable {
    func status() async -> DaemonStatus
    func ensure() async throws -> LoadedDaemonState
    func existingEndpoint() async throws -> LoadedDaemonState?
    /// The daemon refused the protocol `endpoint` speaks: the state in the version it speaks now,
    /// or nil when that is no different.
    func renegotiated(from endpoint: DaemonEndpoint) async throws -> LoadedDaemonState?
}

extension TrailClientDaemonLifecycle {
    /// The daemon on this Mac speaks only this client's version.
    func renegotiated(from _: DaemonEndpoint) async throws -> LoadedDaemonState? { nil }
}

/// The Mac-only capabilities of a client of the local daemon (the full wire, log follow, Network events),
/// reached through `TrailClient.hostServices`. A client of a remote daemon has none.
package protocol TrailHostServices: Sendable {}

/// The client's display name, shared by every copy of a `TrailClient` (a struct).
final class TrailClientNameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var name: String?

    init(_ name: String?) {
        self.name = name.flatMap(TrailClientIdentity.sanitizedName)
    }

    var current: String? {
        lock.withLock { name }
    }

    func set(_ name: String?) {
        let sanitized = name.flatMap(TrailClientIdentity.sanitizedName)
        lock.withLock { self.name = sanitized }
    }
}

final class TrailDaemonNoticeStore: @unchecked Sendable {
    private let lock = NSLock()
    private var notice: DaemonCoexistence.Notice?
    private var consumed = false

    func record(_ value: DaemonCoexistence.Notice) {
        lock.withLock {
            if !consumed, notice == nil { notice = value }
        }
    }

    func take() -> DaemonCoexistence.Notice? {
        lock.withLock {
            guard let notice else { return nil }
            self.notice = nil
            consumed = true
            return notice
        }
    }
}

protocol TrailClientSessionHoldOpening: Sendable {
    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> SessionHold
}

struct SystemTrailClientSessionHoldOpener: TrailClientSessionHoldOpening {
    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> SessionHold {
        try await SessionHoldProtocol.open(
            endpoint: endpoint,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }
}

protocol TrailClientScreenStreamOpening: Sendable {
    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenStream

    /// A watch-only stream of `deviceID` on `endpoint` (`TrailClient.watchScreenStream`).
    func openWatching(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenStream
}

extension TrailClientScreenStreamOpening {
    func openWatching(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenStream {
        try await ScreenStreamProtocol.open(
            endpoint: endpoint,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            watch: true
        )
    }
}

struct SystemTrailClientScreenStreamOpener: TrailClientScreenStreamOpening {
    func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenStream {
        try await ScreenStreamProtocol.open(
            endpoint: endpoint,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
        )
    }
}
