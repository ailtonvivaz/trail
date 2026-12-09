import Foundation
import TrailRuntime
import TrailAPITypes

/// What a per-device state topic carries: the reading, or why there is none right now.
///
/// A device that is off, a Session that is not there yet or a capability the device lacks is a
/// value, not the end of the subscription: the subscriber stays and gets the reading when it is
/// back. Wire shape: `{"state":"available","data":…}` or `{"state":"unavailable","error":…}`.
enum ObservationReading<Value: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    case available(Value)
    case unavailable(Components.Schemas.TrailError)

    private enum CodingKeys: String, CodingKey { case state, data, error }
    private enum State: String, Codable { case available, unavailable }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(State.self, forKey: .state) {
        case .available: self = .available(try container.decode(Value.self, forKey: .data))
        case .unavailable:
            self = .unavailable(try container.decode(Components.Schemas.TrailError.self, forKey: .error))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .available(value):
            try container.encode(State.available, forKey: .state)
            try container.encode(value, forKey: .data)
        case let .unavailable(error):
            try container.encode(State.unavailable, forKey: .state)
            try container.encode(error, forKey: .error)
        }
    }
}

extension ObservationTopicRegistry {
    /// A per-device state topic read by the one poll the daemon runs for it: a single loop per
    /// (topic, device, parameters), alive only while somebody subscribes, whatever the number of
    /// subscribers. `read` is the same finite read the REST route does; a failure becomes an
    /// `unavailable` reading and the loop goes on. Replace the poll with an event source inside
    /// the topic when the platform has one; subscribers do not change.
    static func polledDeviceTopic<Value: Codable & Hashable & Sendable>(
        name: String,
        interval: Duration,
        read: @escaping @Sendable (DeviceID, ObservationKey) async throws -> Value
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: name,
            topicClass: .state,
            scope: .device,
        ) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The \(name) topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            return StateObservationFeed<ObservationReading<Value>>(values: {
                PollingObservationSource(interval: interval) {
                    do {
                        return ObservationReading.available(try await read(deviceID, key))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        let failure = observationPublicError(error)
                        return .unavailable(
                            DaemonWireMapper.errorModel(failure, correlationID: "observation")
                        )
                    }
                }.values()
            })
        }
    }
}
