enum MirrorInteractionIntent: Hashable, Sendable {
    case hover
    case select
    case pointerBegan
    case pointerMoved
    case pointerEnded
    case pointerCancelled
    case type
}

enum MirrorInteractionRoute: Hashable, Sendable {
    case device
    case accessibilityInspector
    case perceptionInspector
    case ignored

    var isInspector: Bool {
        self == .accessibilityInspector || self == .perceptionInspector
    }
}

struct MirrorInteractionPolicy: Hashable, Sendable {
    private let inspectorRoute: MirrorInteractionRoute?

    init(accessibilityInspecting: Bool, perceptionInspecting: Bool) {
        // Accessibility is rendered above Perception in the mirror. During the short
        // lifecycle overlap while tools switch, the topmost inspector owns selection.
        if accessibilityInspecting {
            inspectorRoute = .accessibilityInspector
        } else if perceptionInspecting {
            inspectorRoute = .perceptionInspector
        } else {
            inspectorRoute = nil
        }
    }

    func route(_ intent: MirrorInteractionIntent) -> MirrorInteractionRoute {
        guard let inspectorRoute else {
            switch intent {
            case .hover, .select:
                return .ignored
            case .pointerBegan, .pointerMoved, .pointerEnded, .pointerCancelled, .type:
                return .device
            }
        }

        switch intent {
        case .hover, .select:
            return inspectorRoute
        case .pointerBegan, .pointerMoved, .pointerEnded, .pointerCancelled, .type:
            return .ignored
        }
    }
}
