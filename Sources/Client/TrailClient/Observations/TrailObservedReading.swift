import Foundation
import TrailCoreAPI

/// What a per-device state topic carries: the reading, or why there is none right now (device
/// off, no Session yet, capability missing). An unavailable reading is not the end of the
/// observation: the next reading arrives on the same stream.
public enum TrailObservedReading<Value: Sendable>: Sendable {
    case available(Value)
    case unavailable(TrailClientError)

    public var value: Value? {
        if case let .available(value) = self { return value }
        return nil
    }
}

extension TrailObservedReading: Equatable where Value: Equatable {}

/// Wire shape of a reading: `{"state":"available","data":…}` or `{"state":"unavailable","error":…}`.
struct TrailObservedReadingWire<Payload: Decodable>: Decodable {
    enum State: String, Decodable { case available, unavailable }
    let state: State
    let data: Payload?
    let error: Components.Schemas.TrailError?
}

extension TrailObservationTopic {
    /// A per-device polled state topic whose payload is a reading of a `Decodable` wire type.
    static func reading<Wire: Decodable & SendableMetatype, Reading: Sendable>(
        name: String,
        deviceID: String,
        parameters: [String: String] = [:],
        wire: Wire.Type,
        map: @escaping @Sendable (Wire) throws -> Reading
    ) -> TrailObservationTopic<TrailObservedReading<Reading>> where Value == TrailObservedReading<Reading> {
        TrailObservationTopic<TrailObservedReading<Reading>>(
            name: name,
            deviceID: deviceID,
            parameters: parameters,
            wire: TrailObservedReadingWire<Wire>.self
        ) { reading in
            switch reading.state {
            case .available:
                guard let data = reading.data else { throw TrailObservationDecoding.error(name) }
                return .available(try map(data))
            case .unavailable:
                guard let error = reading.error else { throw TrailObservationDecoding.error(name) }
                return .unavailable(GeneratedModelMapper.clientError(error))
            }
        }
    }
}
