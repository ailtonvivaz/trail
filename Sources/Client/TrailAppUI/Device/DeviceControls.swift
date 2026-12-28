import SwiftUI
import TrailClient
import TrailMedia
import TrailMirror

/// Responsive tier for foldable poses: all poses inline -> `[ Closed, Open, ⋯ ]` -> single pose menu.
public enum FoldBodyFit: Equatable, Sendable {
    case all
    case compact
    case menu
}

/// Pure `Sendable` breakpoint resolution for the bottom device control bar.
///
/// Computed inside `.onGeometryChange(for: DeviceControlsFit.self)` so resizing fires layout
/// updates only when crossing a breakpoint (zero hidden SwiftUI probes, zero per-pixel re-renders).
public struct DeviceControlsFit: Equatable, Sendable {
    public struct Inputs: Sendable {
        public let agentWidths: (full: CGFloat, compact: CGFloat, icon: CGFloat)?
        public let allowsCapture: Bool
        public let recording: Bool
        /// How many system buttons (Home, Back, app switcher) the device has.
        public let systemSlots: Int
        public let canRotate: Bool
        public let hasRotationLock: Bool
        public let foldable: Bool
        public let foldSlots: Int
        public let buttonSide: CGFloat
        public let buttonSpacing: CGFloat
        /// The sound pill's width, 0 while it does not show.
        public let soundWidth: CGFloat

        public init(
            agentWidths: (full: CGFloat, compact: CGFloat, icon: CGFloat)?,
            allowsCapture: Bool,
            recording: Bool,
            systemSlots: Int,
            canRotate: Bool,
            hasRotationLock: Bool,
            foldable: Bool,
            foldSlots: Int,
            buttonSide: CGFloat = 30,
            buttonSpacing: CGFloat = 4,
            soundWidth: CGFloat = 0
        ) {
            self.agentWidths = agentWidths
            self.allowsCapture = allowsCapture
            self.recording = recording
            self.systemSlots = systemSlots
            self.canRotate = canRotate
            self.hasRotationLock = hasRotationLock
            self.foldable = foldable
            self.foldSlots = foldSlots
            self.buttonSide = buttonSide
            self.buttonSpacing = buttonSpacing
            self.soundWidth = soundWidth
        }
    }

    public var agent: AgentBarFit
    public var fold: FoldBodyFit
    public var showsNormalCapture: Bool

    public init(agent: AgentBarFit, fold: FoldBodyFit, showsNormalCapture: Bool) {
        self.agent = agent
        self.fold = fold
        self.showsNormalCapture = showsNormalCapture
    }

    public static let `default` = DeviceControlsFit(
        agent: .fullWithCapture,
        fold: .all,
        showsNormalCapture: true
    )

    public nonisolated static func iconPillWidth(
        slots: Int,
        buttonSide: CGFloat = 30,
        buttonSpacing: CGFloat = 4
    ) -> CGFloat {
        CGFloat(slots) * buttonSide + CGFloat(max(0, slots - 1)) * buttonSpacing + 8
    }

    public nonisolated static func resolve(inputs: Inputs, availableWidth fullWidth: CGFloat) -> DeviceControlsFit {
        // The sound pill never folds: the others share what it leaves.
        let availableWidth = inputs.soundWidth > 0 && fullWidth > 0
            ? max(1, fullWidth - inputs.soundWidth - 8) : fullWidth
        let captureWidth: CGFloat = if inputs.allowsCapture || inputs.recording {
            inputs.recording
                ? max(116, iconPillWidth(slots: 2, buttonSide: inputs.buttonSide, buttonSpacing: inputs.buttonSpacing) + 44)
                : iconPillWidth(slots: 2, buttonSide: inputs.buttonSide, buttonSpacing: inputs.buttonSpacing)
        } else {
            0
        }
        let captureTotal: CGFloat = captureWidth > 0 ? captureWidth + 8 : 0

        let agentFit: AgentBarFit
        if let widths = inputs.agentWidths {
            agentFit = AgentBarFit.resolve(
                availableWidth: availableWidth,
                fullWidth: widths.full,
                compactWidth: widths.compact,
                iconWidth: widths.icon,
                captureWidth: captureWidth,
                allowsCapture: inputs.allowsCapture,
                mustKeepCapture: inputs.recording
            )
        } else {
            agentFit = (inputs.allowsCapture || inputs.recording) ? .fullWithCapture : .fullOnly
        }

        let systemWidth = inputs.systemSlots > 0 ? iconPillWidth(
            slots: inputs.systemSlots,
            buttonSide: inputs.buttonSide,
            buttonSpacing: inputs.buttonSpacing
        ) : 0
        let rotationWidth: CGFloat = inputs.canRotate
            ? iconPillWidth(
                slots: inputs.hasRotationLock ? 2 : 1,
                buttonSide: inputs.buttonSide,
                buttonSpacing: inputs.buttonSpacing
            )
            : 0
        let baseNormalWidth = systemWidth + rotationWidth + (systemWidth > 0 && rotationWidth > 0 ? 8 : 0)

        let defaultFold: FoldBodyFit = .all
        guard availableWidth > 0 else {
            return DeviceControlsFit(
                agent: agentFit,
                fold: defaultFold,
                showsNormalCapture: inputs.allowsCapture || inputs.recording
            )
        }
        guard inputs.foldable, inputs.foldSlots > 0 else {
            let width = baseNormalWidth == 0 ? captureWidth : baseNormalWidth + captureTotal
            let fitsCapture = inputs.allowsCapture && (inputs.recording || width <= availableWidth)
            return DeviceControlsFit(
                agent: agentFit,
                fold: defaultFold,
                showsNormalCapture: fitsCapture || inputs.recording
            )
        }

        let allSlots = inputs.foldSlots
        let compactSlots = min(3, allSlots)
        let allTotal = baseNormalWidth + 8 + iconPillWidth(
            slots: allSlots,
            buttonSide: inputs.buttonSide,
            buttonSpacing: inputs.buttonSpacing
        )
        let compactTotal = baseNormalWidth + 8 + iconPillWidth(
            slots: compactSlots,
            buttonSide: inputs.buttonSide,
            buttonSpacing: inputs.buttonSpacing
        )
        let menuTotal = baseNormalWidth + 8 + iconPillWidth(
            slots: 1,
            buttonSide: inputs.buttonSide,
            buttonSpacing: inputs.buttonSpacing
        )

        let wantsCapture = inputs.allowsCapture || inputs.recording
        if allTotal + (wantsCapture ? captureTotal : 0) <= availableWidth {
            return DeviceControlsFit(agent: agentFit, fold: .all, showsNormalCapture: wantsCapture)
        }
        if compactTotal + (wantsCapture ? captureTotal : 0) <= availableWidth {
            return DeviceControlsFit(agent: agentFit, fold: .compact, showsNormalCapture: wantsCapture)
        }
        if menuTotal + (wantsCapture ? captureTotal : 0) <= availableWidth {
            return DeviceControlsFit(agent: agentFit, fold: .menu, showsNormalCapture: wantsCapture)
        }
        if inputs.recording {
            return DeviceControlsFit(agent: agentFit, fold: .menu, showsNormalCapture: true)
        }
        if compactTotal <= availableWidth {
            return DeviceControlsFit(agent: agentFit, fold: .compact, showsNormalCapture: false)
        }
        return DeviceControlsFit(agent: agentFit, fold: .menu, showsNormalCapture: false)
    }
}

/// The dot on Rotate marks the top of the lit screen. A foldable's inner
/// panel is wide at rest, one quarter turn ahead of its cover.
struct RotateIcon: Equatable {
    let known: Bool
    private let turns: Int

    init(heldTurns: Int?, physicalOrientation: String?, screenShowsWide: Bool) {
        let hold = heldTurns ?? physicalOrientation.flatMap(VideoTimeline.turns)
        known = hold != nil
        let upright = ((hold ?? 0) % 4 + 4) % 4
        let sideways = !upright.isMultiple(of: 2)
        let wideAtRest = screenShowsWide != sideways
        turns = (upright + (wideAtRest ? 1 : 0)) % 4
    }

    /// Keep the angle running as the mirror does, taking a half turn clockwise.
    func angle(after previous: Double? = nil) -> Double {
        let target = Double(turns) * 90
        guard let previous else { return target }
        let delta = (target - previous).remainder(dividingBy: 360)
        return previous + (delta == -180 ? 180 : delta)
    }
}

/// The pills under the device: Home, Rotate, and (on a foldable) poses, plus Capture in `trailing`.
/// While an agent controls the device, input pills morph smoothly inside `GlassEffectContainer`
/// into `AgentControlPill` (`[ <logo> <Name> is using | Take Over ]`) beside Capture.
///
/// What the last device's controls showed, kept outside the generic view so a new device starts from it.
@MainActor private var lastShowedControlPoses = false

public struct DeviceControls<Model: DeviceCanvasModel, Trailing: View>: View {
    let model: Model
    let hasCapture: Bool
    let isRecording: Bool
    /// A detached window with the pointer away: the pills materialize out, leaving the row's space.
    let hidden: Bool
    /// Gets the glass namespace of the container, so the app's pills can name their glass in it.
    let trailing: (Namespace.ID) -> Trailing
    @Environment(\.canvasDensity) private var density
    @State private var lastHomeActivation: Date?
    @State private var optionHeld = false
    @State private var hingeEditing = false
    @State private var poseIconAngle: Double = 0
    @State private var rotateIconAngle: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fit = DeviceControlsFit.default
    @Namespace private var glass
    @State private var showsPoses = lastShowedControlPoses

    public init(
        model: Model,
        hasCapture: Bool = false,
        isRecording: Bool = false,
        hidden: Bool = false,
        @ViewBuilder trailing: @escaping (Namespace.ID) -> Trailing
    ) {
        self.model = model
        self.hasCapture = hasCapture
        self.isRecording = isRecording
        self.hidden = hidden
        self.trailing = trailing
    }

    public var body: some View {
        let controls = model.controls
        let shown = shownPoses(controls)
        // Watching another Trail's screen of this device: that Trail sits in the agent's place,
        // its Take Over included.
        let watchedTrail = model.watchedTrailName.map(AgentControlPill.Holder.otherTrail(named:))
        let controllingAgent = watchedTrail ?? model.presence.controllingAgent.map(AgentControlPill.Holder.init(agent:))
        let runningScenario = watchedTrail == nil ? model.presence.runningScenario : nil
        let agentWidths: (full: CGFloat, compact: CGFloat, icon: CGFloat)? = controllingAgent.map { agent in
            let name = agent.name
            let usingSentence = String(localized: "control.agent_using \(name)")
            let takeOverTitle = String(localized: "control.take_over")
            return AgentBarFit.pillWidths(
                agentName: name,
                usingSentence: usingSentence,
                takeOverTitle: takeOverTitle,
                density: density
            )
        }
        let sound = watchedTrail == nil ? model.soundOutput.flatMap { $0.showsControl ? $0 : nil } : nil
        let inputs = DeviceControlsFit.Inputs(
            agentWidths: agentWidths,
            // Captures belong to the Trail that holds the device: none while watching it.
            allowsCapture: hasCapture && watchedTrail == nil,
            recording: isRecording,
            systemSlots: controls.systemButtons.count,
            canRotate: controls.canRotate,
            hasRotationLock: model.rotationLock.automatic != nil,
            foldable: showsPoses && !shown.isEmpty,
            foldSlots: shown.count,
            buttonSide: density.buttonSide,
            buttonSpacing: density.buttonSpacing,
            soundWidth: sound == nil ? 0 : SoundControlPill.width(
                buttonSide: density.buttonSide, buttonSpacing: density.buttonSpacing
            )
        )

        // Zero-min-width backing bar reads the true proposed width and quantizes it to
        // `DeviceControlsFit` inside `.onGeometryChange`, so live resizing never inflates parent
        // layout or re-renders per pixel.
        Color.clear
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: density.buttonSide + 8)
            .onGeometryChange(for: DeviceControlsFit.self) { proxy in
                DeviceControlsFit.resolve(inputs: inputs, availableWidth: proxy.size.width)
            } action: { newFit in
                fit = newFit
            }
            .overlay {
                GlassEffectContainer(spacing: 8) {
                    if !hidden {
                        HStack(spacing: 8) {
                            if let runningScenario {
                                ScenarioControlPill(
                                    run: runningScenario,
                                    glass: ("system", glass),
                                    isStopping: model.presence.isStoppingScenario,
                                    nudge: model.presence.nudgeCount,
                                    open: model.openScenario.map { open in { open(runningScenario) } },
                                    stop: { model.presence.stopScenario() }
                                )
                                // A bar's text stops growing where the system's bars do.
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                                soundPill(sound, agent: controllingAgent?.name)
                                if fit.showsNormalCapture {
                                    trailing(glass)
                                }
                            } else if let agent = controllingAgent {
                                AgentControlPill(
                                    holder: agent,
                                    glass: ("system", glass),
                                    showsName: fit.agent.showsName,
                                    showsVerb: fit.agent.showsVerb,
                                    nudge: model.presence.nudgeCount
                                ) {
                                    if watchedTrail != nil {
                                        model.perform(.surface(.takeOver))
                                    } else {
                                        model.presence.takeOver()
                                    }
                                }
                                soundPill(sound, agent: controllingAgent?.name)
                                if fit.agent.showsCapture {
                                    trailing(glass)
                                }
                            } else {
                                if !controls.systemButtons.isEmpty {
                                    systemPill(controls.systemButtons)
                                        .disabled(!controls.acceptsInput)
                                }
                                if controls.canRotate {
                                    rotationPill(controls)
                                        .disabled(!controls.acceptsInput)
                                }
                                if showsPoses, !shown.isEmpty {
                                    bodyPill(controls, poses: shown, fit: fit.fold)
                                        .disabled(!controls.acceptsInput)
                                }
                                soundPill(sound, agent: controllingAgent?.name)
                                if fit.showsNormalCapture {
                                    trailing(glass)
                                }
                            }
                        }
                    }
                }
                .environment(\.controlPillMaterializes, hidden)
            }
            .animation(.smooth(duration: 0.25), value: fit)
            .animation(.smooth(duration: 0.25), value: sound == nil)
            .animation(.smooth(duration: 0.25), value: sound?.isSilent)
            .animation(.smooth(duration: 0.25), value: sound?.level == nil)
            .animation(.smooth, value: controls.foldability)
            .animation(.smooth, value: controls.canRotate)
            .animation(.smooth, value: controllingAgent)
            .animation(.smooth, value: runningScenario?.id)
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
                guard previous != nil else {
                    poseIconAngle += delta
                    return
                }
                withAnimation(.snappy) { poseIconAngle += delta }
            }
            .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func soundPill(_ sound: SoundOutputController?, agent: String?) -> some View {
        if let sound { SoundControlPill(sound: sound, glass: ("sound", glass), agentName: agent) }
    }

    // MARK: - System

    private func systemPill(_ buttons: Set<DeviceSystemButton>) -> some View {
        let isAndroid = model.canvasDevice.platform == .android
        return ControlPill(glass: ("system", glass)) {
            if buttons.contains(.home) {
                Button("input.home", symbol: "trail.home") { pressHome(opensSwitcher: buttons.contains(.appSwitcher)) }
                    .help(Text(
                        !buttons.contains(.appSwitcher) ? "input.home" : isAndroid ? "input.home_help.android" : "input.home_help"
                    ))
            }
            if buttons.contains(.back) {
                Button("input.back", systemImage: "chevron.backward") { model.perform(.back) }
                    .help(Text("input.back_help"))
            }
            if buttons.contains(.appSwitcher) {
                if isAndroid {
                    Button("input.recents", symbol: "trail.app-switcher") { model.perform(.appSwitcher) }
                        .help(Text("input.recents_help"))
                } else {
                    Button("input.app_switcher", symbol: "trail.app-switcher") { model.perform(.appSwitcher) }
                        .help(Text("input.app_switcher_help"))
                }
            }
        }
    }

    private func pressHome(opensSwitcher: Bool) {
        guard opensSwitcher else {
            model.perform(.home)
            return
        }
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

    private func rotationPill(_ controls: DeviceControlsState) -> some View {
        let icon = RotateIcon(
            heldTurns: model.physicalAndroidHeldTurns ?? model.bareScreenTurns ?? model.heldQuarterTurns,
            physicalOrientation: controls.physicalOrientation ?? model.screenGeometry?.physicalOrientation,
            screenShowsWide: controls.screenShowsWide
        )
        return ControlPill(glass: ("rotation", glass)) {
            rotateControl(angle: rotateIconAngle ?? icon.angle())
            if let automatic = model.rotationLock.automatic {
                Toggle("rotation_lock.locked", symbol: "trail.rotation-lock", isOn: Binding(
                    get: { !automatic },
                    set: { model.perform(.setRotationAutomatic(!$0)) }
                ))
                .toggleStyle(ControlPillToggleStyle())
                .help(Text(rotationLockHelp(automatic: automatic)))
            }
        }
        .onChange(of: icon, initial: true) { previous, current in
            let animate = previous != current && previous.known && current.known && !reduceMotion
            withAnimation(animate ? .snappy : nil) {
                rotateIconAngle = current.angle(after: rotateIconAngle)
            }
        }
    }

    private func rotationLockHelp(automatic: Bool) -> LocalizedStringResource {
        if automatic { return "rotation_lock.help.lock" }
        return model.rotationLock.state?.changedByTrail == true
            ? "rotation_lock.help.unlock_trail"
            : "rotation_lock.help.unlock_device"
    }

    private func rotate(clockwise: Bool) {
        model.perform(.rotate(clockwise: clockwise))
    }

    @ViewBuilder
    private func rotateControl(angle: Double) -> some View {
        switch density {
        case .pointer:
            Button {
                rotate(clockwise: !optionHeld)
            } label: {
                rotateLabel(left: optionHeld, angle: angle)
            }
            .help(Text(optionHeld ? "input.rotate_left_help" : "input.rotate_option_help"))
        case .touch:
            Menu {
                Button("input.rotate_left") { rotate(clockwise: false) }
                Button("input.rotate_right") { rotate(clockwise: true) }
            } label: {
                rotateLabel(left: false, angle: angle)
            } primaryAction: {
                rotate(clockwise: true)
            }
            .menuIndicator(.hidden)
        }
    }

    private func rotateLabel(left: Bool, angle: Double) -> some View {
        Label {
            Text(left ? "input.rotate_left" : "input.rotate_right")
        } icon: {
            Image(symbol: "trail.rotate-portrait")
                .scaleEffect(x: left ? -1 : 1)
                .rotationEffect(.degrees(angle))
        }
    }

    // MARK: - How the device is held

    private static var allPoses: [FoldPoseName] { [.closed, .book, .open, .laptop, .tent] }

    private func shownPoses(_ controls: DeviceControlsState) -> [FoldPoseName] {
        Self.allPoses.filter(controls.supportedPoses.contains)
    }

    private func bodyPill(_ controls: DeviceControlsState, poses: [FoldPoseName], fit: FoldBodyFit) -> some View {
        let slots: Int = switch fit {
        case .all: poses.count
        case .compact: min(3, poses.count)
        case .menu: 1
        }
        return ControlPill(glass: ("body", glass)) {
            if showsHinge {
                hingeSlider(controls, slots: max(slots, 3))
            } else {
                switch fit {
                case .all:
                    ForEach(poses, id: \.self) { pose in
                        poseButton(pose)
                    }
                case .compact:
                    let primary = poses.filter { $0 == .closed || $0 == .open }
                    let hidden = poses.filter { !primary.contains($0) }
                    if hidden.count == 1 {
                        ForEach(poses, id: \.self) { pose in poseButton(pose) }
                    } else {
                        ForEach(primary, id: \.self) { pose in poseButton(pose) }
                        if !hidden.isEmpty {
                            let holdsHidden = hidden.contains { model.restsInShape(of: $0) }
                            poseMenuButton(
                                title: "input.more",
                                systemImage: "ellipsis",
                                help: "input.fold_poses_more_help",
                                isTinted: holdsHidden,
                                poses: poses
                            )
                        }
                    }
                case .menu:
                    let current = poses.first { model.restsInShape(of: $0) } ?? poses[0]
                    poseMenuButton(
                        title: current.title,
                        systemImage: current.systemImage(on: model.canvasDevice.platform),
                        help: "input.fold_pose_help",
                        isTinted: true,
                        poses: poses
                    )
                }
            }
        }
    }

    private func poseMenuButton(
        title: LocalizedStringResource,
        systemImage: String,
        help: LocalizedStringResource,
        isTinted: Bool,
        poses: [FoldPoseName]
    ) -> some View {
        UpwardMenuButton(title: title, systemImage: systemImage, isTinted: isTinted) {
            poses.map { pose in
                .action(
                    title: String(localized: pose.title),
                    systemImage: pose.systemImage(on: model.canvasDevice.platform),
                    checked: model.restsInShape(of: pose)
                ) {
                    model.perform(.setPose(pose))
                }
            }
        }
        .help(Text(help))
        .accessibilityAddTraits(isTinted ? .isSelected : [])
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
            DeviceSymbol.image(pose.systemImage(on: model.canvasDevice.platform))
                .rotationEffect(.degrees(pose.keepsHeldOrientation ? poseIconAngle : 0))
        }
    }

    private var showsHinge: Bool { optionHeld || hingeEditing }

    // MARK: - Hinge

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

    private static func turn(_ orientation: String?) -> Double {
        switch orientation.flatMap(DevicePhysicalOrientation.init(rawValue:)) {
        case .landscapeLeft: -90
        case .portraitUpsideDown: 180
        case .landscapeRight: 90
        default: 0
        }
    }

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
