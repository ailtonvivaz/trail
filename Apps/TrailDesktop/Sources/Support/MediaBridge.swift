import Foundation
import TrailClient
import TrailMedia
import TrailMirror
import TrailVideoTiming

// The desktop's wire models handed to TrailMedia, which draws without knowing the client.

extension CapturePauses {
    /// The same choice in the shared timing rule.
    var handling: StillStretchHandling {
        switch self {
        case .skip: .skip
        case .keep: .keep
        case .speedUp: .speedUp
        }
    }
}

extension VideoSource {
    /// `captions`: draw what the screen reader said, as the export does when asked to. `pauses`: what
    /// the still stretches the daemon found become, as the export does.
    init(_ capture: Capture, captions: Bool = false, pauses: CapturePauses = .keep) {
        self.init(
            folder: URL(fileURLWithPath: capture.path, isDirectory: true),
            segments: (capture.video?.segments ?? []).map {
                .init(file: $0.file, panel: $0.panel, startMilliseconds: $0.startMilliseconds, width: $0.width, height: $0.height)
            },
            timelineFile: capture.video?.timeline ?? "timeline.jsonl",
            durationMilliseconds: capture.video?.durationMilliseconds,
            foldModel: capture.foldModel,
            audio: capture.video.flatMap { video -> VideoSource.Audio? in
                guard case let .recorded(track) = video.sound else { return nil }
                return .init(file: track.file, startMilliseconds: track.startMilliseconds)
            },
            captions: captions ? (capture.video?.captions ?? []).map {
                VideoCaption(
                    text: $0.text,
                    start: Double($0.startMilliseconds) / 1_000,
                    end: Double($0.endMilliseconds) / 1_000,
                    wholeEnd: $0.wholeEndMilliseconds.map { Double($0) / 1_000 }
                )
            } : [],
            timeMap: capture.video.flatMap { video -> VideoTimeMap? in
                guard let duration = video.durationMilliseconds, let stretches = video.stillStretches else { return nil }
                return VideoTimeMap(
                    duration: UInt64(max(0, duration)) * 1_000_000,
                    stillStretches: stretches.map {
                        let start = UInt64(max(0, $0.startMilliseconds)) * 1_000_000
                        return start ..< start + UInt64(max(0, $0.durationMilliseconds)) * 1_000_000
                    },
                    handling: pauses.handling
                )
            }
        )
    }
}

extension Capture {
    /// The 3D model a foldable Capture is drawn on, by the hardware model it was taken on; nil
    /// for a single-panel device or a foldable without its own model.
    var foldModel: FoldDeviceModel? {
        foldable ? FoldDeviceModel(hardwareModel: hardwareModel) : nil
    }
}

extension DeviceShell {
    init(_ frame: MirrorDeviceFrame) {
        self.init(
            frameSize: frame.frameSize,
            displayRect: frame.displayRect,
            cornerRadii: [
                frame.cornerRadii.topLeft,
                frame.cornerRadii.topRight,
                frame.cornerRadii.bottomRight,
                frame.cornerRadii.bottomLeft,
            ],
            quarterTurns: frame.screenGeometry.contentRotation.rawValue,
            layers: frame.layers.map { layer in
                let role: DeviceShell.Role = switch layer.role {
                case .shellUnderlay: .underlay
                case .shellOverlay: .overlay
                case .displayMask: .mask
                }
                return DeviceShell.Layer(
                    role: role,
                    maskShowsScreen: layer.maskPolarity != .occludedAlpha,
                    sourceRect: layer.sourceRect,
                    destinationRect: layer.destinationRect,
                    data: layer.data
                )
            }
        )
    }
}

extension DeviceShell {
    /// The frame kept in a Capture's package, its layers read from there; nil when one is
    /// unreadable. Layers of a role this app does not know are left out.
    init?(_ frame: CaptureFrame, package: URL) {
        func rect(_ r: ScreenRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.width, height: r.height) }
        var layers: [DeviceShell.Layer] = []
        for layer in frame.layers {
            let role: DeviceShell.Role
            switch layer.role {
            case "shell_underlay": role = .underlay
            case "shell_overlay": role = .overlay
            case "display_mask": role = .mask
            default: continue
            }
            do {
                layers.append(DeviceShell.Layer(
                    role: role,
                    maskShowsScreen: layer.maskPolarity != "occluded_alpha",
                    sourceRect: rect(layer.source),
                    destinationRect: rect(layer.destination),
                    data: try Data(contentsOf: package.appendingPathComponent(layer.file))
                ))
            } catch {
                DesktopLog.runtime.debug("Capture frame layer unreadable error=\(error: error)")
                return nil
            }
        }
        self.init(
            frameSize: CGSize(width: frame.size.width, height: frame.size.height),
            displayRect: rect(frame.screenRect),
            cornerRadii: frame.cornerRadii.map { CGFloat($0) },
            quarterTurns: frame.contentRotation,
            layers: layers
        )
    }
}

extension FoldScreenHighlight {
    init?(node: DesktopAccessibilityNode, geometry: MirrorScreenGeometry, selected: Bool) {
        guard let frame = node.frame,
              let rect = ScreenCoordinateTransform.normalizedDeviceRect(
                  fromScreenPointRect: frame,
                  screenGeometry: geometry
              )
        else { return nil }
        self.init(rect: rect, selected: selected)
    }
}
