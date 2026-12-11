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

    /// The device whose last screen a request's references are read against, set by the handler
    /// around the mapping of that request.
    @TaskLocal static var device: DeviceID?

    private let lock = NSLock()
    private var screens: [DeviceID: [String: String]] = [:]

    /// Keeps the references of a screen the agent is about to read. The reference is the element's
    /// `node-<n>` identifier; an element without one cannot be referred to.
    func record(_ snapshot: PerceptionSnapshot, deviceID: DeviceID) {
        var references: [String: String] = [:]
        references.reserveCapacity(snapshot.elements.count)
        for element in snapshot.elements where element.elementID.hasPrefix("node-") {
            references[element.elementID] = element.stableID
        }
        lock.withLock { screens[deviceID] = references }
    }

    /// The stable identity behind `e23` (or `@e23`) on the device's last screen; `nil` when no
    /// screen was shown or it had no such element.
    func stableID(forReference reference: String, deviceID: DeviceID) -> String? {
        guard let identifier = Self.elementIdentifier(forReference: reference) else { return nil }
        return lock.withLock { screens[deviceID]?[identifier] }
    }

    /// `e23` and `@e23` name the element `node-23`.
    static func elementIdentifier(forReference reference: String) -> String? {
        let bare = reference.hasPrefix("@") ? String(reference.dropFirst()) : reference
        guard bare.first == "e", bare.count > 1, bare.dropFirst().allSatisfy(\.isNumber) else { return nil }
        return "node-" + bare.dropFirst()
    }

    func forget(deviceID: DeviceID) {
        lock.withLock { _ = screens.removeValue(forKey: deviceID) }
    }
}
