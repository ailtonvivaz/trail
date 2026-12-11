import Foundation
import TrailCaptureFrame
import TrailRuntime

/// What a framed Capture is drawn from, read the same on every host: the export's style and the
/// device's shell as the Capture keeps it.
enum DaemonCaptureFrameInputs {
    /// The device's shell from the art the Capture keeps; nil when it has none.
    static func shell(_ manifest: DaemonCaptureManifest, folder: URL) -> DeviceShell? {
        DaemonCaptureStore.frameArt(manifest, folder: folder).map(deviceShell)
    }

    static func style(_ options: DaemonCaptureExportOptions) -> CaptureStyle {
        func rgb(_ color: DaemonCaptureExportOptions.Color) -> CaptureStyle.RGB {
            CaptureStyle.RGB(red: color.red, green: color.green, blue: color.blue)
        }
        let aspect: CaptureStyle.Aspect = switch options.aspect {
        case .square: .square
        case .portrait: .portrait
        case .fourByFive: .fourByFive
        case .landscape: .landscape
        }
        return CaptureStyle(
            background: options.background.map { .color(rgb($0)) } ?? .none,
            aspect: aspect,
            showsTouches: options.touches,
            touchColor: rgb(options.touchColor)
        )
    }

    static func deviceShell(_ frame: DaemonCaptureFrameArt) -> DeviceShell {
        func rect(_ r: ScreenRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.width, height: r.height) }
        return DeviceShell(
            frameSize: CGSize(width: frame.frameSize.width, height: frame.frameSize.height),
            displayRect: rect(frame.displayRect),
            cornerRadii: [
                frame.cornerRadii.topLeft,
                frame.cornerRadii.topRight,
                frame.cornerRadii.bottomRight,
                frame.cornerRadii.bottomLeft,
            ].map { CGFloat($0) },
            quarterTurns: frame.contentRotation,
            layers: frame.layers.map { layer in
                let role: DeviceShell.Role = switch layer.role {
                case .shellUnderlay: .underlay
                case .shellOverlay: .overlay
                case .displayMask: .mask
                }
                return DeviceShell.Layer(
                    role: role,
                    maskShowsScreen: layer.maskPolarity != .occludedAlpha,
                    sourceRect: rect(layer.sourceRect),
                    destinationRect: rect(layer.destinationRect),
                    data: layer.png
                )
            }
        )
    }
}
