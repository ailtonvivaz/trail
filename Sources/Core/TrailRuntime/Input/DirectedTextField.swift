import Foundation

/// A field is identified before the first write. Text, tree positions and screen coordinates
/// can all change during editing, and a different field can inherit any of them.
struct DirectedTextField: Sendable, Hashable {
    private struct Container: Sendable, Hashable {
        let role: PerceptionRole
        let identifier: String?
        let owner: String?
    }

    private let deviceID: DeviceID
    private let sessionID: String
    private let generation: UInt64
    private let applicationID: String
    private let identifier: String
    private let role: PerceptionRole
    private let containers: [Container]

    init?(target: ElementTarget, in snapshot: PerceptionSnapshot) {
        guard let identifier = target.accessibilityIdentifier,
              !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              target.ordinal == nil,
              let role = target.role, FillVerifier.isTextEntry(role),
              let match = Self.unique(identifier, role: role, in: snapshot)
        else { return nil }
        deviceID = snapshot.deviceID
        sessionID = snapshot.sessionID
        generation = snapshot.generation
        applicationID = snapshot.applicationID
        self.identifier = identifier
        self.role = role
        containers = match.containers
    }

    func locate(in snapshot: PerceptionSnapshot) -> PerceptionElement? {
        guard snapshot.deviceID == deviceID, snapshot.sessionID == sessionID,
              snapshot.applicationID == applicationID, snapshot.generation == generation,
              let match = Self.unique(identifier, role: role, in: snapshot),
              match.containers == containers
        else { return nil }
        return match.element
    }

    private static func unique(
        _ identifier: String, role: PerceptionRole, in snapshot: PerceptionSnapshot
    ) -> (element: PerceptionElement, containers: [Container])? {
        guard snapshot.projection == .canonical, !snapshot.truncated, snapshot.omittedElementCount == 0,
              let index = snapshot.elements.firstIndex(where: { $0.accessibilityIdentifier == identifier }),
              !snapshot.elements[(index + 1)...].contains(where: { $0.accessibilityIdentifier == identifier })
        else { return nil }
        let field = snapshot.elements[index]
        guard field.role == role, field.enabled, !field.frameInScreenPoints.isEmpty,
              field.clippedFields?.isEmpty != false,
              ElementQueryResolver.isOnScreen(field, geometry: snapshot.geometry)
        else { return nil }
        var parent = field.parentElementID
        var containers: [Container] = []
        for ancestor in snapshot.elements[..<index].reversed() where ancestor.elementID == parent {
            // List views can reuse both the editor and the row identifier for another item.
            guard ancestor.role != .listItem, ancestor.role != .list,
                  ancestor.role == .application || !ancestor.frameInScreenPoints.isEmpty
            else { return nil }
            containers.append(Container(
                role: ancestor.role, identifier: ancestor.accessibilityIdentifier, owner: ancestor.systemOwner))
            parent = ancestor.parentElementID
        }
        guard parent == nil else { return nil }
        return (field, containers)
    }
}

extension ElementQueryResolver {
    /// Only a structural child can receive text on behalf of a wrapper. Tap forwarding can
    /// also use overlapping siblings, which does not establish a keyboard destination.
    static func resolveEditor(_ query: ElementQuery, in snapshot: PerceptionSnapshot) throws -> ResolvedElementQuery {
        let resolved = try resolve(query, in: snapshot)
        guard case let .found(selected, count, .exact) = select(query, in: snapshot),
              count == 1 || query.index != nil
        else { throw unidentifiedEditor }
        let editor: ResolvedElementQuery
        if FillVerifier.isTextEntry(selected.role) {
            guard selected == resolved.element else { throw unidentifiedEditor }
            editor = resolved
        } else {
            guard selected.role == .other,
                  let index = snapshot.elements.firstIndex(of: selected)
            else { throw unidentifiedEditor }
            let children = snapshot.elements[(index + 1)...].prefix { $0.depth > selected.depth }
            let fields = children.filter { FillVerifier.isTextEntry($0.role) }
            guard fields.count == 1, let child = fields.first,
                  resolved.element == selected || resolved.element == child,
                  let id = child.accessibilityIdentifier
            else { throw unidentifiedEditor }
            editor = try resolve(ElementQuery(accessibilityIdentifier: id, role: child.role), in: snapshot)
            guard editor.element == child else { throw unidentifiedEditor }
        }
        guard DirectedTextField(target: editor.nativeTarget, in: snapshot) != nil else { throw unidentifiedEditor }
        return editor
    }

    private static var unidentifiedEditor: TrailError {
        TrailError(
            code: .targetNotActionable,
            message: "Trail couldn’t identify a single text field. Check the field and its focus before typing.",
            details: [.init(key: "reason", value: "text_field_unidentified")])
    }
}
