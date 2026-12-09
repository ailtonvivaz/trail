import Foundation
import TrailClient
import TrailMedia

/// How Trail names and draws each Duo pose (`FoldPoseName`).
extension FoldPoseName {
    public var title: LocalizedStringResource {
        switch self {
        case .closed: "fold.pose.closed"
        case .tent: "fold.pose.tent"
        case .laptop: "fold.pose.laptop"
        case .book: "fold.pose.book"
        case .open: "fold.pose.open"
        }
    }

    public var systemImage: String { systemImage(on: .ios) }

    /// The pose's symbol: Apple's Duo symbols on iOS, Trail's own Pixel Fold drawings (`trail.fold.*`)
    /// on Android. A Pixel Fold has no tent, so the tent keeps the Duo's name there (never shown).
    public func systemImage(on platform: DevicePlatform) -> String {
        if platform == .android {
            switch self {
            case .closed: return "trail.fold.closed"
            case .laptop: return "trail.fold.laptop"
            case .book: return "trail.fold.book"
            case .open: return "trail.fold.open"
            case .tent: break
            }
        }
        return switch self {
        case .closed: "iphone.duo"
        case .tent: "iphone.duo.standing.landscape"
        case .laptop: "iphone.duo.seated"
        case .book: "iphone.duo.open.partial.landscape"
        case .open: "iphone.duo.open.landscape"
        }
    }

    // Draw it with `DeviceSymbol.image`: a system before 27.2 has no Duo symbols and gets Trail's copy.

    /// Whether the pose is taken in the orientation the device is held in now, so the pill draws
    /// it turned that way: the daemon stands the tent and the laptop their own way, as Device Hub
    /// does, and keeps it for the others.
    public var keepsHeldOrientation: Bool {
        ownOrientation == nil
    }
}
