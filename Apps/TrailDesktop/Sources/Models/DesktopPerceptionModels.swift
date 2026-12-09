import Foundation

enum PerceptionPresentationState: Hashable, Sendable {
    case idle
    case requiresApplication
    case loading
    case live
    case refreshing
    case latencyPaused
    case empty
    case unavailable(PresentationError)
    case failed(PresentationError)
}

enum PerceptionRefreshTier: String, Hashable, Sendable {
    case fast
    case responsive
    case slow
    case manual

    var targetPeriod: Duration? {
        switch self {
        case .fast: .milliseconds(250)
        case .responsive: .milliseconds(500)
        case .slow: .seconds(1)
        case .manual: nil
        }
    }
}

struct PerceptionRefreshPolicy: Hashable, Sendable {
    private(set) var recentDurations: [Double] = []
    private(set) var consecutiveFailures = 0
    let sampleLimit: Int

    init(sampleLimit: Int = 8) {
        self.sampleLimit = max(1, sampleLimit)
    }

    mutating func record(durationMilliseconds: Double) -> PerceptionRefreshTier {
        consecutiveFailures = 0
        recentDurations.append(max(0, durationMilliseconds))
        if recentDurations.count > sampleLimit {
            recentDurations.removeFirst(recentDurations.count - sampleLimit)
        }
        return tier
    }

    mutating func recordFailure() -> PerceptionRefreshTier {
        consecutiveFailures += 1
        return tier
    }

    var tier: PerceptionRefreshTier {
        if consecutiveFailures >= 3 { return .manual }
        guard !recentDurations.isEmpty else { return .responsive }
        let ordered = recentDurations.sorted()
        let index = min(ordered.count - 1, Int(ceil(Double(ordered.count) * 0.95)) - 1)
        switch ordered[index] {
        case ...200: return .fast
        case ...500: return .responsive
        case ...1_500: return .slow
        default: return .manual
        }
    }
}

struct PerceptionTreeNode: Identifiable, Hashable, Sendable {
    let element: DesktopPerceptionElement
    let children: [PerceptionTreeNode]?

    var id: String { element.stableID }

    func filtered(terms: [String]) -> PerceptionTreeNode? {
        guard !terms.isEmpty else { return self }
        let matchingChildren = children?
            .compactMap { $0.filtered(terms: terms) }
        guard element.matchesPerceptionTerms(terms) || matchingChildren?.isEmpty == false else {
            return nil
        }
        return PerceptionTreeNode(
            element: element,
            children: matchingChildren?.isEmpty == false ? matchingChildren : nil
        )
    }
}

enum PerceptionTree {
    static func project(_ elements: [DesktopPerceptionElement]) -> [PerceptionTreeNode] {
        var ordered: [DesktopPerceptionElement] = []
        var byID: [String: DesktopPerceptionElement] = [:]
        var stableIDs: Set<String> = []
        for element in elements where byID[element.id] == nil && stableIDs.insert(element.stableID).inserted {
            byID[element.id] = element
            ordered.append(element)
        }

        var childrenByParent: [String: [DesktopPerceptionElement]] = [:]
        var roots: [DesktopPerceptionElement] = []
        for element in ordered {
            if let parentID = element.parentID,
               byID[parentID] != nil,
               hasAcyclicParentChain(elementID: element.id, parentID: parentID, elementsByID: byID)
            {
                childrenByParent[parentID, default: []].append(element)
            } else {
                roots.append(element)
            }
        }

        func node(for element: DesktopPerceptionElement) -> PerceptionTreeNode {
            let children = childrenByParent[element.id]?.map { node(for: $0) }
            return PerceptionTreeNode(
                element: element,
                children: children?.isEmpty == false ? children : nil
            )
        }
        return roots.map(node(for:))
    }

    static func filter(_ roots: [PerceptionTreeNode], query: String) -> [PerceptionTreeNode] {
        let terms = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \Character.isWhitespace)
            .map(String.init)
        guard !terms.isEmpty else { return roots }
        return roots.compactMap { $0.filtered(terms: terms) }
    }

    private static func hasAcyclicParentChain(
        elementID: String,
        parentID: String,
        elementsByID: [String: DesktopPerceptionElement]
    ) -> Bool {
        var visited: Set<String> = [elementID]
        var candidateID: String? = parentID
        while let currentID = candidateID, let current = elementsByID[currentID] {
            guard visited.insert(currentID).inserted else { return false }
            candidateID = current.parentID
        }
        return true
    }
}

private extension DesktopPerceptionElement {
    func matchesPerceptionTerms(_ terms: [String]) -> Bool {
        let searchable = [
            displayName,
            role,
            platformRole,
            accessibilityIdentifier,
            label,
            title,
            value,
            placeholder,
        ]
            .compactMap { $0 }
            .joined(separator: " ")
        return terms.allSatisfy { searchable.localizedCaseInsensitiveContains($0) }
    }
}
