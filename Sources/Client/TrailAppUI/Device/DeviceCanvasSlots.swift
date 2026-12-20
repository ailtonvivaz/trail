import SwiftUI
import TrailClient
import TrailMedia
import TrailMirror

/// What each app puts in the shared canvas that the other has no counterpart for (yet): the
/// canvas decides where each slot sits and when it shows, the app only what it holds. A slot
/// becomes shared once the paired client has the capability too (canvas plan §5.6), never by
/// checking the platform. Every slot defaults to nothing.
@MainActor
public protocol DeviceCanvasSlots {
    associatedtype Header: View = EmptyView
    associatedtype Status: View = EmptyView
    associatedtype Notice: View = EmptyView
    associatedtype SurfaceAccessory: View = EmptyView
    associatedtype OffActions: View = EmptyView
    associatedtype UseActions: View = EmptyView
    associatedtype ScreenOverlay: View = EmptyView
    associatedtype TrailingPills: View = EmptyView
    associatedtype ScreenInput: View = EmptyView
    associatedtype FoldInput: View = EmptyView
    associatedtype ShellDecoration: ViewModifier = EmptyModifier
    associatedtype WindowBar: View = EmptyView

    /// Above the device (the Desktop: the app pill).
    @ViewBuilder func header() -> Header
    /// The pill at the top of a live screen (the Desktop: a link opening, enrollment, a crash).
    @ViewBuilder func status() -> Status
    /// The app's own notices under the device's ladder. Always in the canvas so their state and
    /// work outlive a notice of the ladder over them; `coveredByDevice` says to show nothing.
    @ViewBuilder func notice(coveredByDevice: Bool) -> Notice
    /// In a notice of the ladder, between its words and its actions (the Desktop: a failure's
    /// Details and Copy).
    @ViewBuilder func surfaceAccessory(_ surface: DeviceSurface) -> SurfaceAccessory
    /// Above Start on the device-off notice (the Desktop: the Simulator services switch).
    @ViewBuilder func offActions() -> OffActions
    /// Above Use on a physical device's notice, for the route it is reached by.
    @ViewBuilder func useActions(route: DeviceSurfaceRoute) -> UseActions
    /// Over the live 2D screen, above its input and the touches (the Desktop: the inspectors'
    /// marks and the protected screen's notice). Laid out over the whole screen viewport.
    @ViewBuilder func screenOverlay(_ screen: CanvasScreenContext) -> ScreenOverlay
    /// After the device controls, in their glass container (the Desktop: the capture pill).
    @ViewBuilder func trailingPills(glass: Namespace.ID) -> TrailingPills
    /// Whether `trailingPills` renders a Capture pill (`[ 📷 ● ]`) that participates in responsive bottom-bar fit.
    var hasTrailingCapture: Bool { get }
    /// Whether a video recording is currently active on this device (Capture is never dropped while recording).
    var isRecording: Bool { get }
    /// The layer that takes input over the live 2D screen, as big as its viewport (the Desktop:
    /// pointer, keyboard and the inspectors' hover). The canvas draws the touch it leaves.
    @ViewBuilder func screenInput(_ screen: CanvasScreenContext) -> ScreenInput
    /// The layer that takes input over the 3D mirror of a foldable, as big as the canvas.
    @ViewBuilder func foldInput(_ fold: CanvasFoldContext) -> FoldInput
    /// Around the 2D device, for what a window of its own adds to it (the Desktop: dragging the
    /// window by the shell, and resizing it by the device's corners).
    func shellDecoration(_ shell: CanvasShellContext) -> ShellDecoration
    /// Over the device in a window of its own that draws its bar in the canvas
    /// (`DeviceCanvasWindow.hasBar`; the Desktop: the capsule), `windowBarTop` from the top.
    @ViewBuilder func windowBar() -> WindowBar
}

/// The 2D device as `shellDecoration` sees it.
public struct CanvasShellContext: Sendable {
    /// The shell as held and the room its buttons take; nil until its artwork resolves, and for a
    /// foldable, which the 3D scene draws.
    public let shell: DeviceDrawnShell?
    /// The decorated view is the device's slot padded by these: in a window of its own the device's
    /// frame reaches past its slot, so what hangs past it (its resize corners) takes the pointer.
    public var slotInsets = EdgeInsets()

    /// The device's slot in the decorated view of `size`.
    public func slot(in size: CGSize) -> CGRect {
        CGRect(x: slotInsets.leading, y: slotInsets.top,
               width: max(0, size.width - slotInsets.leading - slotInsets.trailing),
               height: max(0, size.height - slotInsets.top - slotInsets.bottom))
    }
}

/// The live 2D screen as a slot sees it: the viewport the picture is fitted in, where it lands,
/// and the touch the canvas draws.
public struct CanvasScreenContext {
    /// The screen's viewport: the display opening inside a shell, the whole mirror area without.
    public let viewport: CGSize
    /// Maps the picture to the viewport; nil until the stream reports its geometry.
    public let transform: ScreenCoordinateTransform?
    /// Whether a shell is drawn around the screen.
    public let hasShell: Bool
    /// The touch under the pointer or finger, drawn by the canvas over the picture.
    public let touch: Binding<TouchTrail>

    /// The upright normalized device point under a viewport point; nil off the picture.
    public func devicePoint(at location: CGPoint) -> CGPoint? {
        transform?.normalizedDevicePoint(fromViewPoint: location)
    }
}

/// The 3D mirror of a foldable as its input slot sees it.
public struct CanvasFoldContext {
    /// The device's fold driver; its `mirror` maps view points to the lit screen.
    public let driver: FoldDeviceDriver
    /// The touch the canvas draws onto the lit screen.
    public let touch: Binding<TouchTrail>
}

/// How far what replaces the device controls reaches above their row (a Scenario's open step list):
/// the toast sits over it.
public struct DeviceControlsOverhang: PreferenceKey {
    public static let defaultValue: CGFloat = 0
    public static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension DeviceCanvasSlots where ShellDecoration == EmptyModifier {
    public func shellDecoration(_ shell: CanvasShellContext) -> EmptyModifier { EmptyModifier() }
}

extension DeviceCanvasSlots where WindowBar == EmptyView {
    public func windowBar() -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots {
    public var hasTrailingCapture: Bool { false }
    public var isRecording: Bool { false }
}

extension DeviceCanvasSlots where Header == EmptyView {
    public func header() -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where Status == EmptyView {
    public func status() -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where Notice == EmptyView {
    public func notice(coveredByDevice: Bool) -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where SurfaceAccessory == EmptyView {
    public func surfaceAccessory(_ surface: DeviceSurface) -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where OffActions == EmptyView {
    public func offActions() -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where UseActions == EmptyView {
    public func useActions(route: DeviceSurfaceRoute) -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where ScreenOverlay == EmptyView {
    public func screenOverlay(_ screen: CanvasScreenContext) -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where TrailingPills == EmptyView {
    public func trailingPills(glass: Namespace.ID) -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where ScreenInput == EmptyView {
    public func screenInput(_ screen: CanvasScreenContext) -> EmptyView { EmptyView() }
}

extension DeviceCanvasSlots where FoldInput == EmptyView {
    public func foldInput(_ fold: CanvasFoldContext) -> EmptyView { EmptyView() }
}
