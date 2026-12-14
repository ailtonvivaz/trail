import Foundation
import TrailRuntime

/// The element references (`e23`) of the last screen shown to an agent, per device.
///
/// A snapshot numbers its elements for the reader (`e23 button "Pay"`). The number is the element's
/// position in the tree that snapshot came from, so it means the same element only while the
/// screen stays as it was. Each time the daemon hands an agent a screen it keeps what those
/// numbers named: the element's stable identity. A later request that points at `e23` is turned
/// into that identity and looked up in a fresh read, so an element that is gone is refused instead
/// of an unrelated one being touched.
final class AgentScreenReferences: @unchecked Sendable {
    static let shared = AgentScreenReferences()

    struct Reader: Hashable, Sendable {
        let deviceID: DeviceID
        let kind: SessionClientKind
        let instanceID: String
    }

    struct Reference: Sendable {
        let stableID: String
        let screen: ObservationReference
    }

    @TaskLocal static var reader: Reader?

    private let lock = NSLock()
    private var screens: [Reader: (ObservationReference, [String: String])] = [:]
    private var order: [Reader] = []

    /// `snapshot` is the screen as the agent was shown it (projected, so `node-N` is the `eN` it read).
    func record(_ snapshot: PerceptionSnapshot, for reader: Reader) {
        var references: [String: String] = [:]
        references.reserveCapacity(snapshot.elements.count)
        for element in snapshot.elements where element.elementID.hasPrefix("node-") {
            references[element.elementID] = element.stableID
        }
        lock.withLock {
            // Old clients can go away without notice. Eviction makes references fail closed.
            order.removeAll { $0 == reader }
            if order.count >= 128 { screens.removeValue(forKey: order.removeFirst()) }
            order.append(reader)
            screens[reader] = (snapshot.reference, references)
        }
    }

    func resolve(_ reference: String, for reader: Reader) -> Reference? {
        guard let identifier = Self.elementIdentifier(forReference: reference) else { return nil }
        return lock.withLock {
            guard let (screen, nodes) = screens[reader], let stableID = nodes[identifier] else { return nil }
            return Reference(stableID: stableID, screen: screen)
        }
    }

    /// `e23` and `@e23` name the element `node-23`.
    static func elementIdentifier(forReference reference: String) -> String? {
        let bare = reference.hasPrefix("@") ? String(reference.dropFirst()) : reference
        guard bare.first == "e", bare.count > 1, bare.dropFirst().allSatisfy(\.isNumber) else { return nil }
        return "node-" + bare.dropFirst()
    }
}
