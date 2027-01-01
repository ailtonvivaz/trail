import Foundation
import TrailInstallation
import TrailAPITypes

/// A named subscription on the daemon's multiplexed observation channel (`GET /v0/observations`).
///
/// A topic only says what to watch and how to decode its payload; `TrailClient.observe(_:)`
/// owns the connection, the cursor and the reconnects.
public struct TrailObservationTopic<Value: Sendable>: Sendable {
    public let name: String
    public let deviceID: String?
    public let parameters: [String: String]
    /// Decodes the topic's payload straight from the whole wire message the daemon sent, reading
    /// the member named by the key (`value` for state, `event` for flow).
    let decode: @Sendable (Data, TrailObservationPayloadKey) throws -> Value

    init(
        name: String,
        deviceID: String? = nil,
        parameters: [String: String] = [:],
        decode: @escaping @Sendable (Data, TrailObservationPayloadKey) throws -> Value
    ) {
        self.name = name
        self.deviceID = deviceID
        self.parameters = parameters
        self.decode = decode
    }

    /// A topic whose payload is a `Decodable` wire type mapped to the public value. The decode closure
    /// is `@Sendable` and names `Wire`, so its metatype has to be sendable too.
    init<Wire: Decodable & SendableMetatype>(
        name: String,
        deviceID: String? = nil,
        parameters: [String: String] = [:],
        wire: Wire.Type,
        map: @escaping @Sendable (Wire) throws -> Value
    ) {
        self.init(name: name, deviceID: deviceID, parameters: parameters) { data, key in
            let envelope = try TrailObservationDecoding.decode(
                TrailObservationEnvelope<Wire>.self,
                data,
                field: name
            )
            guard let payload = key == .value ? envelope.value : envelope.event else {
                throw TrailObservationDecoding.error(name)
            }
            return try TrailObservationDecoding.map(name) { try map(payload) }
        }
    }
}

/// Which member of an observation message carries the topic payload.
enum TrailObservationPayloadKey: Sendable {
    case value
    case event
}

/// The message seen through its payload members only; every other member is ignored.
struct TrailObservationEnvelope<Payload: Decodable>: Decodable {
    let value: Payload?
    let event: Payload?
}

/// One element of an observation stream.
public enum TrailObserved<Value: Sendable>: Sendable {
    /// State topic: the snapshot and every change.
    case value(Value, revision: UInt64)
    /// Flow topic: one event, in order.
    case event(Value, offset: UInt64)
    /// Flow topic: `count` events were dropped for this subscriber (it read too slowly).
    case dropped(count: Int)
    /// Flow topic: the history gap could not be replayed; the caller reloads what it needs.
    case resynchronized
    /// The connection was lost and is being re-established; the last value may be old.
    case stale(TrailClientError)
    /// After `.stale`: the connection is back and the last value is still the current one
    /// (the resubscribe answered `unchanged`).
    case current
}

extension TrailObserved {
    /// The carried value for `.value` and `.event`; nil for every other element.
    public var value: Value? {
        switch self {
        case let .value(value, _), let .event(value, _): value
        case .dropped, .resynchronized, .stale, .current: nil
        }
    }
}

extension TrailObserved: Equatable where Value: Equatable {}

extension TrailObservationTopic where Value == TrailRemoteAccessStatus {
    /// Local access settings and pairing progress. Only the approver's dedicated read carries a nearby code.
    public static var remoteAccess: Self {
        Self(name: "remoteAccess", wire: Components.Schemas.RemoteAccessStatus.self) { status in
            guard status.pairingSession == nil, status.pendingRequests.allSatisfy({ $0.confirmationCode.isEmpty })
            else {
                throw TrailObservationDecoding.error("remoteAccess")
            }
            return OpenAPIWireClient.mapRemoteAccessStatus(status)
        }
    }
}

// MARK: - Wave 0 topics

extension TrailObservationTopic where Value == DeviceList {
    /// The device catalog: every device that appears, leaves or changes state.
    public static var devices: TrailObservationTopic<DeviceList> {
        TrailObservationTopic(name: "devices", wire: Components.Schemas.DeviceListResponse.self) {
            try GeneratedModelMapper.deviceList($0)
        }
    }
}

extension TrailObservationTopic where Value == [SessionSnapshot] {
    /// The daemon's global Runtime Session registry, without acquiring a Session lease.
    public static var sessions: TrailObservationTopic<[SessionSnapshot]> {
        TrailObservationTopic(name: "sessions", wire: SessionsPayload.self) {
            try $0.snapshots.map(GeneratedModelMapper.session)
        }
    }

    private struct SessionsPayload: Decodable {
        let snapshots: [Components.Schemas.SessionSnapshot]
    }
}

extension TrailObservationTopic where Value == ApplicationContextSnapshot {
    /// The selected device's application context, latest-only.
    public static func applicationContext(deviceID: String) -> TrailObservationTopic<ApplicationContextSnapshot> {
        TrailObservationTopic(
            name: "applicationContext",
            deviceID: deviceID,
            wire: Components.Schemas.ApplicationContextResponse.self
        ) {
            // The generated response and the public snapshot share one JSON shape; this is the same
            // hop the former application-context follow performed.
            try JSONDecoder().decode(ApplicationContextSnapshot.self, from: JSONEncoder().encode($0))
        }
    }
}

extension TrailObservationTopic where Value == CrashChange {
    /// Every crash of a watched device as it is created or changes, in order and never coalesced.
    public static var crashes: TrailObservationTopic<CrashChange> {
        TrailObservationTopic(name: "crashes", wire: CrashPayload.self) {
            guard let kind = CrashChange.Kind(rawValue: $0.change) else {
                throw TrailObservationDecoding.error("crashChange")
            }
            return CrashChange(kind: kind, crash: try GeneratedModelMapper.crashSummary($0.crash))
        }
    }

    private struct CrashPayload: Decodable {
        let change: String
        let crash: Components.Schemas.CrashSummary
    }
}

enum TrailObservationDecoding {
    static func decode<Wire: Decodable>(_ type: Wire.Type, _ data: Data, field: String) throws -> Wire {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw Self.error(field)
        }
    }

    /// Runs a wire-to-public mapping, keeping `TrailClientError` as is and reporting anything else as
    /// a protocol mismatch on `field`.
    static func map<Result>(_ field: String, _ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch let error as TrailClientError {
            throw error
        } catch {
            throw Self.error(field)
        }
    }

    static func error(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon sent an invalid observation event.",
            details: [.init(key: "field", value: field)]
        )
    }
}

extension TrailObservationTopic where Value == CaptureListResult {
    /// The Capture gallery, newest first: every Capture saved, video started or stopped, import
    /// and delete, from any client.
    public static var captures: TrailObservationTopic<CaptureListResult> {
        TrailObservationTopic(name: "captures", wire: Components.Schemas.CaptureListResponse.self) {
            CaptureListResult(
                captures: try $0.captures.map(GeneratedModelMapper.capture),
                pageScans: $0.pageScans?.map { PageScan(deviceId: $0.deviceId, pages: $0.pages) },
                metadata: try GeneratedModelMapper.metadata($0.metadata)
            )
        }
    }
}

/// The hardware profiles whose shell art Trail downloaded into its data folder.
public struct DeviceArtState: Sendable, Hashable, Codable {
    public let profiles: [String]

    public init(profiles: [String]) {
        self.profiles = profiles
    }
}

extension TrailObservationTopic where Value == DeviceArtState {
    /// The shell art Trail downloaded (`deviceArt`, global): a frame request never waits for it, so
    /// a frame or a fold's 3D model that lacked the art is resolved again when its profile appears.
    public static var deviceArt: TrailObservationTopic<DeviceArtState> {
        TrailObservationTopic(name: "deviceArt", wire: DeviceArtState.self) { $0 }
    }
}

/// The managed `trail` command link's state (`TrailCommandLinkStatus`).
public typealias CommandLinkState = TrailCommandLinkStatus

extension TrailObservationTopic where Value == CommandLinkState {
    /// The `trail` command link in the user's terminal folder (`commandLink`, global): every
    /// `trail cli install|remove`, Desktop action or outside change of that folder, as the daemon
    /// sees it. The `PATH` facts (`directoryIsOnPath`, `firstOnPath`) are each client's own
    /// (`TrailCommandLink`), not part of the payload.
    public static var commandLink: TrailObservationTopic<CommandLinkState> {
        TrailObservationTopic(name: "commandLink", wire: CommandLinkState.self) { $0 }
    }
}
