import Foundation

/// The flat accessibility observation rebuilt as a tree for the Elements outline, from each
/// node's `parentIndex`. React Native screens are mostly chains of unnamed wrappers ~25 levels
/// deep; `compacted()` folds them so the 320 pt column keeps room for names.
struct AccessibilityElementTree: Identifiable, Hashable, Sendable {
    let node: DesktopAccessibilityNode
    var children: [AccessibilityElementTree]
    /// Unnamed single-child containers folded into this node by `compacted()`.
    var hiddenWrappers = 0

    var id: Int { node.index }

    static func roots(of nodes: [DesktopAccessibilityNode]) -> [AccessibilityElementTree] {
        let known = Set(nodes.map(\.index))
        var childrenByParent: [Int: [DesktopAccessibilityNode]] = [:]
        var roots: [DesktopAccessibilityNode] = []
        for node in nodes {
            if let parent = node.parentIndex, known.contains(parent) {
                childrenByParent[parent, default: []].append(node)
            } else {
                roots.append(node)
            }
        }
        func build(_ node: DesktopAccessibilityNode) -> AccessibilityElementTree {
            AccessibilityElementTree(node: node, children: (childrenByParent[node.index] ?? []).map(build))
        }
        return roots.map(build)
    }

    var isUnnamed: Bool { node.label == nil && node.value == nil && node.identifier == nil }
    /// An unnamed container: shows its platform class, like Xcode's view debugger, so a deep
    /// chain still reads as structure.
    var isWrapper: Bool { isUnnamed && !children.isEmpty }

    /// The name the row shows; nil for an unnamed leaf.
    var title: String? {
        if let label = node.label { return label.isEmpty ? "\"\"" : label }
        if let value = node.value { return value }
        if let identifier = node.identifier { return identifier }
        return isWrapper ? node.role ?? node.subrole : nil
    }

    /// For an unnamed container: the first texts inside it, so a list of identical cells still
    /// tells rows apart.
    var summary: String? {
        guard isWrapper else { return nil }
        let texts = descendantLabels.prefix(3)
        return texts.isEmpty ? nil : texts.joined(separator: ", ")
    }

    private var descendantLabels: [String] {
        children.flatMap { child in (child.node.label.map { [$0] } ?? []) + child.descendantLabels }
    }

    var count: Int { 1 + children.reduce(0) { $0 + $1.count } }
    var depth: Int { 1 + (children.map(\.depth).max() ?? 0) }
    var branchIDs: [Int] { (children.isEmpty ? [] : [id]) + children.flatMap(\.branchIDs) }

    func compacted() -> AccessibilityElementTree {
        var tree = self
        tree.children = children.map { $0.compacted() }
        guard tree.isWrapper, tree.children.count == 1 else { return tree }
        var only = tree.children[0]
        only.hiddenWrappers += 1 + tree.hiddenWrappers
        return only
    }

    /// The branch kept for a search: matching nodes and the path to them.
    func filtered(_ query: String) -> AccessibilityElementTree? {
        if node.matches(query: query) { return self }
        let kept = children.compactMap { $0.filtered(query) }
        guard !kept.isEmpty else { return nil }
        var copy = self
        copy.children = kept
        return copy
    }

    func find(_ id: Int) -> AccessibilityElementTree? {
        if self.id == id { return self }
        for child in children { if let hit = child.find(id) { return hit } }
        return nil
    }

    /// The icon of the role Trail reads for the element. A secure field and a title are not roles of their own.
    var systemImage: String {
        if node.secure { return "trail.secure-field" }
        if node.heading == true { return "trail.title" }
        guard node.canonicalRole == .group || node.canonicalRole == .other else { return node.canonicalRole.symbol }
        if isWrapper { return "trail.container" }
        return isUnnamed ? "trail.unknown-element" : "trail.group"
    }
}
