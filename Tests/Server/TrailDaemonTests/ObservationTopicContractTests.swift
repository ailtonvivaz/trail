import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

/// The topics `x-trail-topics` in `Contracts/websocket.yaml` lists and the topics the daemon
/// registers are one set: a topic added or changed on one side only fails here.
@Suite("Observation topics match the websocket contract")
struct ObservationTopicContractTests {
    private struct ContractTopic: Equatable, CustomStringConvertible {
        let name: String
        let topicClass: String
        let scope: String
        var description: String { "\(name):\(topicClass):\(scope)" }
    }

    @Test("Names, class and scope equal ObservationTopicRegistry.standard")
    func registryMatchesContract() throws {
        let contract = try Self.contractTopics()
        let registered = try Self.registeredTopics()

        #expect(!contract.isEmpty)
        #expect(
            Set(registered.map(\.name)) == Set(contract.map(\.name)),
            "Only in contract: \(Set(contract.map(\.name)).subtracting(registered.map(\.name)).sorted()); only in registry: \(Set(registered.map(\.name)).subtracting(contract.map(\.name)).sorted())"
        )
        #expect(Set(contract.map(\.name)).count == contract.count, "The contract lists a topic twice.")
        #expect(Set(registered.map(\.name)).count == registered.count, "The registry has a topic twice.")
        for topic in contract {
            guard let match = registered.first(where: { $0.name == topic.name }) else { continue }
            #expect(match == topic, "Topic \(topic.name): contract \(topic), registry \(match)")
        }
    }

    // MARK: Sources

    private static func registeredTopics() throws -> [ContractTopic] {
        let registry = ObservationTopicRegistry.standard(application: try makeApplication())
        return registry.all.map {
            ContractTopic(name: $0.name, topicClass: $0.topicClass.rawValue, scope: $0.scope.rawValue)
        }
    }

    /// Reads the `x-trail-topics` block: top-level list items with `name`, `class` and `scope`.
    private static func contractTopics() throws -> [ContractTopic] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Contracts/websocket.yaml")
        let text = try String(contentsOf: url, encoding: .utf8)
        var topics: [ContractTopic] = []
        var inBlock = false
        var name: String?
        var topicClass: String?
        var scope: String?

        func flush() {
            if let name, let topicClass, let scope {
                topics.append(ContractTopic(name: name, topicClass: topicClass, scope: scope))
            }
            name = nil
            topicClass = nil
            scope = nil
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("x-trail-topics:") {
                inBlock = true
                continue
            }
            guard inBlock else { continue }
            // The block ends at the next top-level key.
            if let first = line.first, first != " ", first != "-", first != "#" { break }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- name:") {
                flush()
                name = Self.scalar(trimmed.dropFirst("- name:".count))
            } else if trimmed.hasPrefix("class:") {
                topicClass = Self.scalar(trimmed.dropFirst("class:".count))
            } else if trimmed.hasPrefix("scope:") {
                scope = Self.scalar(trimmed.dropFirst("scope:".count))
            }
        }
        flush()
        return topics
    }

    private static func scalar(_ text: Substring) -> String {
        text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    private static func makeApplication() throws -> DaemonApplication {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Contract iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: UUID().uuidString,
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [FakeSessionAdapter(devices: [device])],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        return DaemonApplication(runtimeService: service, screenStreamClock: clock)
    }
}
