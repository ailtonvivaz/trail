import Foundation
import TrailLogging

/// The reasons a platform can supply when one of a mirror's surfaces leaves the screen.
public enum MirrorHiddenReason: String, Sendable {
    case surfaceRemoved = "surface removed"
    case windowMinimized = "window minimized"
    case windowHidden = "window hidden"
    case windowOccluded = "window occluded"
    case stageManagerStrip = "window in Stage Manager strip"
    case otherSpace = "window on another Space"
    case appHidden = "app hidden"
    case sceneInactive = "scene inactive"
    case pictureInPictureEnded = "Picture in Picture ended or paused"
}

extension MirrorHiddenReason: TrailLogSafe {
    public var trailLogText: String { rawValue }
}

/// Any visible surface wants video. Only the transition to no visible surfaces is delayed.
@MainActor
final class MirrorVisibility {
    private var visibleSurfaces: Set<UUID> = []
    private var pendingPause: Task<Void, Never>?
    private let grace: Duration
    private let onChange: @MainActor (MirrorHiddenReason?) -> Void
    private(set) var wantsVideo = false

    init(
        grace: Duration = .milliseconds(1500),
        onChange: @escaping @MainActor (MirrorHiddenReason?) -> Void
    ) {
        self.grace = grace
        self.onChange = onChange
    }

    func update(_ surface: UUID, hidden: MirrorHiddenReason?) {
        if let hidden {
            guard visibleSurfaces.remove(surface) != nil, visibleSurfaces.isEmpty else { return }
            pendingPause = Task { [weak self, grace] in
                do {
                    try await Task.sleep(for: grace)
                } catch {
                    MirrorLog.stream.debug("Stream visibility pause cancelled: \(error: error)")
                    return
                }
                guard !Task.isCancelled, let self else { return }
                pendingPause = nil
                wantsVideo = false
                onChange(hidden)
            }
        } else {
            visibleSurfaces.insert(surface)
            pendingPause?.cancel()
            pendingPause = nil
            guard !wantsVideo else { return }
            wantsVideo = true
            onChange(nil)
        }
    }

    func waitForPause() async {
        await pendingPause?.value
    }
}
