import TrailMirror

/// Why a mirror refuses a local touch. A reader restriction still allows keyboard input.
public enum MirrorTouchBlock {
    case controlled(MirrorPlatformColor)
    case watchingOtherTrail
    case voiceOver

    public var color: MirrorPlatformColor {
        switch self {
        case let .controlled(color): color
        case .watchingOtherTrail: .systemOrange
        case .voiceOver: .systemRed
        }
    }
}

extension DevicePresenceController {
    public func touchBlock(
        watchingOtherTrail: Bool = false,
        voiceOverBlocksTouch: Bool = false
    ) -> MirrorTouchBlock? {
        if watchingOtherTrail { return .watchingOtherTrail }
        if let color = ringColor { return .controlled(color) }
        return voiceOverBlocksTouch ? .voiceOver : nil
    }
}
