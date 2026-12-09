import Foundation
import Synchronization
import TrailRuntime

extension ObservationTopicRegistry {
    /// A per-device state topic whose value is an object of named parts, each the value of its own
    /// part topic (same key, same client): `{"<part>": <its value>, …}`. Each part keeps its own
    /// source and cadence; the composite sends the whole object, once every part has its first
    /// value, then whenever one part changes. The part descriptors are not registered: they exist
    /// only inside the composite.
    static func compositeDeviceTopic(
        name: String,
        parts: [(name: String, descriptor: ObservationTopicDescriptor)]
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: name,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            guard key.deviceID != nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The \(name) topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            var feeds: [(String, any ObservationFeed)] = []
            for part in parts {
                feeds.append((part.name, try await part.descriptor.makeFeed(key, client)))
            }
            return CompositeStateObservationFeed(parts: feeds)
        }
    }
}

/// Runs every part feed and emits `{"<part>": <its bytes>, …}` (keys sorted, as every feed
/// encodes) whenever a part emits, once all have. A part that ends ends the composite.
struct CompositeStateObservationFeed: ObservationFeed {
    let parts: [(String, any ObservationFeed)]

    func run(emit: @escaping @Sendable (Data) async -> Void) async throws {
        let latest = CompositeObservationParts(names: parts.map(\.0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (name, feed) in parts {
                group.addTask {
                    try await feed.run { body in
                        if let composite = latest.record(body, for: name) {
                            await emit(composite)
                        }
                    }
                }
            }
            // The first part that finishes (it never does while the device is observed) ends all.
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}

/// The newest bytes of each part, and the composite they make.
final class CompositeObservationParts: Sendable {
    private let names: [String]
    private let latest = Mutex<[String: Data]>([:])

    init(names: [String]) {
        self.names = names.sorted()
    }

    /// Keeps `body` as part `name`; the composite once every part has a value, else nil.
    func record(_ body: Data, for name: String) -> Data? {
        latest.withLock { latest -> Data? in
            latest[name] = body
            guard latest.count == names.count else { return nil }
            var composite = Data("{".utf8)
            for (index, part) in names.enumerated() {
                if index > 0 { composite.append(Data(",".utf8)) }
                composite.append(Data("\"\(part)\":".utf8))
                composite.append(latest[part] ?? Data("null".utf8))
            }
            composite.append(Data("}".utf8))
            return composite
        }
    }
}
