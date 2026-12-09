import SwiftUI
import TrailClient
import TrailMedia
import TrailMirror

/// The pills under the device, as Device Hub lays them out: Home and Rotate, then (on a foldable)
/// how the device is held. What an app keeps of the screen (the Desktop's Screenshot, Record and
/// Captures) comes in `trailing`, inside the same glass container so its pills morph with these.
/// Holding Option swaps the poses for the hinge slider at the same width. On a finger (`.touch`
/// density) there is no Option: a long press on Rotate offers the left turn, and the poses that
/// are not Closed or Open go behind "More".
///
/// Shake, restart and shut down live in the device menu (⋯) in the Desktop's window toolbar; app
/// lifecycle in the app pill above the mirror.
/// What the last device's controls showed, kept outside the generic view (a generic type has no
/// stored statics) so a new one starts from it.
@MainActor private var lastShowedControlPoses = false

public struct DeviceControls<Model: DeviceCanvasModel, Trailing: View>: View {
    let model: Model
    /// Gets the glass namespace of the container, so the app's pills can name their glass in it.
    let trailing: (Namespace.ID) -> Trailing
    @Environment(\.canvasDensity) private var density
    /// When Home was last activated: a second activation within the double-activation interval
    /// opens the App Switcher, as pressing the button twice does. The first is never held back.
    @State private var lastHomeActivation: Date?
    @State private var optionHeld = false
    @State private var hingeEditing = false
    /// The pose icons' turn, following the device's orientation the short way round.
    @State private var poseIconAngle: Double = 0
    /// The rotate icon's turn: portrait at 0, a quarter turn per change of the screen's shape,
    /// in the direction of the last turn asked (opening the Duo turns it clockwise).
    @State private var rotateIconAngle: Double = 0
    @State private var rotateClockwise = true
    @Namespace private var glass
    /// Whether the poses pill shows. Each device gets its own controls, so this starts from what
    /// the last one showed and animates to the device's own once known: the pill morphs out
    /// when a foldable gives way to another device, and never pops in late for a foldable.
    @State private var showsPoses = lastShowedControlPoses

    public init(model: Model, @ViewBuilder trailing: @escaping (Namespace.ID) -> Trailing) {
        self.model = model
        self.trailing = trailing
    }

    public var body: some View {
        let controls = model.controls
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                // Input waits for the session.
                systemPill
                    .disabled(!controls.acceptsInput)
                if controls.canRotate {
                    rotationPill(controls)
                        .disabled(!controls.acceptsInput)
                }
                // A pill with no pose would be an empty capsule: it waits for the poses the Mac
                // reports (the driver reads the fold again until it does).
                if showsPoses, !controls.supportedPoses.isEmpty {
                    bodyPill(controls)
                        .disabled(!controls.acceptsInput)
                }
                trailing(glass)
            }
        }
        // Pills that come and go (another device) morph out of the system pill.
        .animation(.smooth, value: controls.foldability)
        .animation(.smooth, value: controls.canRotate)
        .onChange(of: controls.foldability, initial: true) { _, foldability in
            guard let foldability else { return }
            lastShowedControlPoses = foldability
            guard showsPoses != foldability else { return }
            withAnimation(.smooth) { showsPoses = foldability }
        }
        .onChange(of: controls.acceptsInput, initial: true) { _, accepts in
            AppUILog.canvas.info(
                "Device controls accept input=\(accepts, privacy: .public) device=\(model.canvasDevice.id, privacy: .id) blockers=\(model.controls.inputBlockers.joined(separator: ","), privacy: .private)"
            )
        }
        .onOptionKeyChanged { held in
            optionHeld = held
        }
        .onAppear { poseIconAngle = Self.turn(controls.physicalOrientation) }
        .onChange(of: controls.physicalOrientation) { previous, orientation in
            let delta = (Self.turn(orientation) - poseIconAngle).remainder(dividingBy: 360)
            // The fold is read after the pill shows: the first known orientation is where the
            // device already is, not a turn, so it is placed without animating.
            guard previous != nil else {
                poseIconAngle += delta
                return
            }
            withAnimation(.snappy) { poseIconAngle += delta }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - System

    private var systemPill: some View {
        let isAndroid = model.canvasDevice.platform == .android
        return ControlPill(glass: ("system", glass)) {
            Button("input.home", systemImage: "house", action: pressHome)
                .help(Text(isAndroid ? "input.home_help.android" : "input.home_help"))

            // iOS has no system Back; its edge-swipe stand-in stays in the menu bar.
            if isAndroid {
                Button("input.back", systemImage: "chevron.backward") { model.perform(.back) }
                    .help(Text("input.back_help"))
                Button("input.recents", systemImage: "iphone.app.switcher") { model.perform(.appSwitcher) }
                    .help(Text("input.recents_help"))
            } else {
                Button("input.app_switcher", systemImage: "iphone.app.switcher") { model.perform(.appSwitcher) }
                    .help(Text("input.app_switcher_help"))
            }
        }
    }

    /// Home on every activation; the second one within the interval also opens the App Switcher
    /// (Android: Recents), as the hardware button pressed twice.
    private func pressHome() {
        let now = Date.now
        if let lastHomeActivation, now.timeIntervalSince(lastHomeActivation) <= PlatformTiming.doubleActivationInterval {
            self.lastHomeActivation = nil
            model.perform(.appSwitcher)
        } else {
            lastHomeActivation = now
            model.perform(.home)
        }
    }

    // MARK: - Rotation

    /// How the device is held, in a group of its own on every device.
    private func rotationPill(_ controls: DeviceControlsState) -> some View {
        ControlPill(glass: ("rotation", glass)) {
            rotateControl
            // A device in the user's hand: its rotation lock, lit while locked.
            if let automatic = model.rotationLock.automatic {
                Toggle("rotation_lock.locked", systemImage: "lock.rotation", isOn: Binding(
                    get: { !automatic },
                    set: { model.perform(.setRotationAutomatic(!$0)) }
                ))
                .toggleStyle(ControlPillToggleStyle())
                .help(Text(rotationLockHelp(automatic: automatic)))
            }
        }
        .onAppear { rotateIconAngle = controls.screenShowsWide ? 90 : 0 }
        .onChange(of: controls.screenShowsWide) { _, _ in
            withAnimation(.snappy) { rotateIconAngle += rotateClockwise ? 90 : -90 }
        }
    }

    private func rotationLockHelp(automatic: Bool) -> LocalizedStringResource {
        if automatic { return "rotation_lock.help.lock" }
        return model.rotationLock.state?.changedByTrail == true
            ? "rotation_lock.help.unlock_trail"
            : "rotation_lock.help.unlock_device"
    }

    private func rotate(clockwise: Bool) {
        rotateClockwise = clockwise
        model.perform(.rotate(clockwise: clockwise))
    }

    /// A click turns right, or left while Option is held. A finger has no Option: a tap turns
    /// right and a long press opens the two turns.
    @ViewBuilder
    private var rotateControl: some View {
        switch density {
        case .pointer:
            Button {
                rotate(clockwise: !optionHeld)
            } label: {
                rotateLabel(left: optionHeld)
            }
            .help(Text(optionHeld ? "input.rotate_left_help" : "input.rotate_option_help"))
        case .touch:
            Menu {
                Button("input.rotate_left") { rotate(clockwise: false) }
                Button("input.rotate_right") { rotate(clockwise: true) }
            } label: {
                rotateLabel(left: false)
            } primaryAction: {
                rotate(clockwise: true)
            }
            .menuIndicator(.hidden)
        }
    }

    private func rotateLabel(left: Bool) -> some View {
        Label {
            Text(left ? "input.rotate_left" : "input.rotate_right")
        } icon: {
            // One symbol turned to the lit screen's shape, the way the device turned.
            // Its arrows run counterclockwise as drawn, so the default (clockwise) turn
            // shows it mirrored.
            Image(systemName: "rectangle.portrait.rotate")
                .scaleEffect(x: left ? 1 : -1)
                .rotationEffect(.degrees(rotateIconAngle))
        }
    }

    // MARK: - How the device is held

    /// Every pose; how the device is held is Girar's. The daemon turns the tent and the laptop
    /// to their own orientation and keeps it for the others. Which half stays still is chosen by
    /// turning the 3D model by hand.
    private static var allPoses: [FoldPoseName] { [.closed, .book, .open, .laptop, .tent] }

    /// Only the poses the daemon says this device can hold (a Pixel Fold has no tent).
    private func shownPoses(_ controls: DeviceControlsState) -> [FoldPoseName] {
        Self.allPoses.filter(controls.supportedPoses.contains)
    }

    /// The poses drawn in the pill itself and the ones behind "More". The Mac keeps all inline; a
    /// finger has room for Closed and Open, and a single other pose is shown directly rather than
    /// behind a menu of one.
    private func split(_ controls: DeviceControlsState) -> (inline: [FoldPoseName], more: [FoldPoseName]) {
        let shown = shownPoses(controls)
        guard density == .touch else { return (shown, []) }
        let inline = shown.filter { $0 == .closed || $0 == .open }
        let more = shown.filter { !inline.contains($0) }
        return more.count == 1 ? (shown, []) : (inline, more)
    }

    private func bodyPill(_ controls: DeviceControlsState) -> some View {
        let poses = split(controls)
        return ControlPill(glass: ("body", glass)) {
            if showsHinge {
                hingeSlider(controls, slots: poses.inline.count + (poses.more.isEmpty ? 0 : 1))
            } else {
                ForEach(poses.inline, id: \.self) { pose in
                    poseButton(pose)
                }
                if !poses.more.isEmpty {
                    // Every pose, the ones in the pill too: the menu then says which one the
                    // device rests in, whichever it is.
                    morePoses(shownPoses(controls), tintedFor: poses.more)
                }
            }
        }
    }

    private func poseButton(_ pose: FoldPoseName) -> some View {
        let resting = model.restsInShape(of: pose)
        return Button {
            model.perform(.setPose(pose))
        } label: {
            poseLabel(pose)
        }
        .buttonStyle(ControlPillButtonStyle(isTinted: resting))
        .help(Text(pose.title))
        .accessibilityAddTraits(resting ? .isSelected : [])
    }

    private func poseLabel(_ pose: FoldPoseName) -> some View {
        Label {
            Text(pose.title)
        } icon: {
            // Held the way the device is held now, as Device Hub draws them; a pose
            // with its own orientation keeps its preset drawing.
            DeviceSymbol.image(pose.systemImage(on: model.canvasDevice.platform))
                .rotationEffect(.degrees(pose.keepsHeldOrientation ? poseIconAngle : 0))
        }
    }

    /// Every pose behind the finger's pill, which has no room for all of them. The one the device
    /// rests in is checked; between two poses (the hinge at any other angle) none is. The button
    /// is tinted while the device rests in a pose only the menu has (`hidden`), as a pose button.
    private func morePoses(_ poses: [FoldPoseName], tintedFor hidden: [FoldPoseName]) -> some View {
        let holdsCurrent = hidden.contains { model.restsInShape(of: $0) }
        return Menu {
            ForEach(poses, id: \.self) { pose in
                Toggle(isOn: Binding {
                    model.restsInShape(of: pose)
                } set: { _ in
                    model.perform(.setPose(pose))
                }) {
                    poseLabel(pose)
                }
            }
        } label: {
            Label("input.more", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .foregroundStyle(holdsCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .accessibilityAddTraits(holdsCurrent ? .isSelected : [])
    }

    /// The slider stays while it is dragged, even if Option is let go.
    private var showsHinge: Bool { optionHeld || hingeEditing }

    // MARK: - Hinge

    /// Takes exactly the space of the buttons it replaces (a button's side each, one spacing
    /// apart), so the pill keeps its width when Option swaps them.
    private func hingeSlider(_ controls: DeviceControlsState, slots: Int) -> some View {
        let count = max(slots, 1)
        return Slider(value: hingeAngle(), in: 0 ... 180) {
            Text("input.hinge_angle")
        } onEditingChanged: { editing in
            hingeEditing = editing
            if !editing { model.perform(.endHingeDrive) }
        }
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, 6)
        .frame(width: CGFloat(count) * density.buttonSide + CGFloat(count - 1) * density.buttonSpacing)
        .help(Text("input.hinge_angle_help"))
    }

    /// Degrees clockwise the device is turned from portrait (landscape-left: top turned left).
    private static func turn(_ orientation: String?) -> Double {
        switch orientation.flatMap(DevicePhysicalOrientation.init(rawValue:)) {
        case .landscapeLeft: -90
        case .portraitUpsideDown: 180
        case .landscapeRight: 90
        default: 0
        }
    }

    /// Follows the hinge as poses change it; dragging moves the real hinge live.
    private func hingeAngle() -> Binding<Double> {
        Binding(
            get: { model.controls.hingeAngle },
            set: { model.perform(.driveHinge(to: $0)) }
        )
    }
}

extension DeviceControls where Trailing == EmptyView {
    public init(model: Model) {
        self.init(model: model) { _ in EmptyView() }
    }
}
