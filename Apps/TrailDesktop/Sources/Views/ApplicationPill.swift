import AppKit
import SwiftUI
import TrailAppUI
import TrailMirror

/// The active app over the device's mirror: which app every tool looks at, its lifecycle menu,
/// and — only when the app is not simply in front — its state with at most one action. The width
/// follows the content and animates between states.
struct ApplicationPill: View {
    @Bindable var controller: ApplicationController
    let device: DesktopDevice
    /// Who else uses the device, and their touches: the presence button shows while someone does.
    let presence: DevicePresenceController
    let touches: MirrorRemoteTouches
    /// Whether the app's menu and action respond. Only those: who uses the device stays
    /// readable while the app cannot be acted on (connecting, mirror down).
    var actionsEnabled = true
    @State private var confirming: ApplicationPillAction?
    @State private var installing = false

    private static let animation: Animation = .smooth(duration: 0.3)

    private var platform: DesktopDevicePlatform { device.platform }
    /// A device that only ever runs one app has none to choose or install.
    private var choosesApplication: Bool { device.supports("select_app") }
    private var hasMenu: Bool {
        choosesApplication || device.installsApplications || !device.applicationActions.isEmpty
    }

    var body: some View {
        HStack(spacing: 10) {
            applicationMenu
                .disabled(!actionsEnabled || presence.isLocked)
            // No identity swap between states: a replaced view keeps its slot while it fades
            // out, which made the width jump at the end. The frame animates instead.
            if statusKey != nil {
                Divider().frame(height: 16)
                statusView
                    .contentTransition(.interpolate)
                    .disabled(!actionsEnabled || presence.isLocked)
            }
        }
        .font(.callout)
        .lineLimit(1)
        .padding(4)
        .fixedSize()
        .clipShape(.capsule) // new state text stays inside while the capsule grows
        .glassEffect(.regular, in: .capsule)
        .help(lockReason ?? Text(verbatim: ""))
        .animation(Self.animation, value: statusKey)
        .animation(Self.animation, value: controller.selectedApplicationID)
        .alert(
            confirming.map { Text($0.title(controller.selectedApplication?.name ?? "")) } ?? Text(verbatim: ""),
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { action in
            Button(action.confirm, role: action.isDestructive ? .destructive : nil) { run(action) }
            Button("action.cancel", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
        .fileImporter(
            isPresented: $installing,
            allowedContentTypes: ApplicationArtifactPolicy.contentTypes(for: platform),
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result {
                controller.install(candidates: urls, platform: platform)
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Changing the app under a Scenario or an agent would break what it is doing.
    private var lockReason: Text? {
        if presence.runningScenario != nil { return Text("app_pill.locked.scenario") }
        return presence.controllingAgent.map { Text("presence.using.one \($0.client.displayName)") }
    }

    private var applicationMenu: some View {
        Menu {
            if !choosesApplication {
                EmptyView()
            } else if !controller.pickerApplications.isEmpty {
                Picker("application.context.picker", selection: selection) {
                    ForEach(controller.pickerApplications) { application in
                        Label {
                            Text(application.name)
                        } icon: {
                            // A native menu item draws an NSImage, not a SwiftUI view.
                            Image(nsImage: ApplicationIcon.menuImage(controller.icons[application.id]))
                        }
                        .tag(Optional(application.id))
                    }
                }
                .pickerStyle(.inline)
                Divider()
            } else if controller.inventory == nil, let error = controller.inventoryError {
                Section("apps.load_failed") {
                    Text(error.localizationKey)
                    if error.retryable {
                        Button("action.retry", symbol: "trail.restart") {
                            controller.retryInventory()
                        }
                    }
                }
                Divider()
            } else if controller.inventory == nil, controller.isLoadingInventory {
                Text("applications.loading")
                Divider()
            }
            if device.installsApplications {
                Button("app_pill.install", systemImage: "square.and.arrow.down") { installing = true }
                Divider()
            }
            ForEach(device.applicationActions) { action in
                Button(action.menuTitle, symbol: action.systemImage) { confirming = action }
                    .disabled(
                        controller.selectedApplicationID == nil
                            || (action == .terminate && controller.selectedPresence == .notRunning)
                    )
            }
        } label: {
            HStack(spacing: 8) {
                if let application = controller.selectedApplication {
                    ApplicationIcon(icon: controller.selectedApplicationIcon, size: 22)
                    Text(application.name)
                        .fontWeight(.semibold)
                        .contentTransition(.interpolate)
                } else {
                    // Same slot as the logo, so the pill keeps its shape; reads as a placeholder.
                    Image(symbol: "trail.no-app")
                        .font(.system(size: 18))
                        .frame(width: 22, height: 22)
                        .foregroundStyle(.secondary)
                    Text("app_pill.choose")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if hasMenu {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            // Short names ("Maps") made a stub of a pill: name stays left, chevron right.
            .frame(minWidth: 132)
        }
        .menuStyle(.button)
        .task(id: controller.pickerApplications.map(\.id)) { await controller.loadPickerIcons() }
        // Same hover capsule as the device controls under the mirror.
        .buttonStyle(ControlPillButtonStyle(wide: true))
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(controller.isBusy || !hasMenu)
        .accessibilityLabel(Text("application.context.picker"))
        .help(Text("application.context.picker_help"))
    }

    /// Identifies what the status area shows, so changes animate and never keep a stale width.
    private var statusKey: String? {
        if let operation = controller.activeOperation, operation.operation.reportsInPill {
            return "busy:\(operation.operation.rawValue)"
        }
        if controller.inventory == nil, case .unavailable = controller.availability { return nil }
        if controller.inventory == nil {
            if let error = controller.inventoryError {
                return error.retryable ? "inventory_failed:retry" : "inventory_failed"
            }
            return controller.isLoadingInventory ? "loading" : nil
        }
        if let hint = controller.hintedApplication { return "hint:\(hint.id)" }
        guard controller.selectedApplicationID != nil else { return nil }
        if controller.selectedIsBehindAnotherApplication { return "behind" }
        switch controller.selectedPresence {
        // Covered means a system alert is over the app: the mirror already shows it.
        case .foreground, .obscured, .unknown: return nil
        case let presence: return "presence:\(presence.rawValue)"
        }
    }

    @ViewBuilder
    private var statusView: some View {
        if let operation = controller.activeOperation, operation.operation.reportsInPill {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                // The pill already names its app; only an operation on another app names that one.
                Text(operation.operation.busyTitle(
                    operation.targetApplicationID == controller.selectedApplicationID
                        ? nil
                        : controller.activeOperationApplicationName
                ))
            }
            .foregroundStyle(.secondary)
            .padding(.trailing, 10)
        } else if controller.inventory == nil {
            if let error = controller.inventoryError {
                HStack(spacing: 8) {
                    Label("apps.load_failed", symbol: "trail.warning")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.secondary)
                        .help(Text(error.localizationKey))
                    if error.retryable {
                        Button("action.retry", action: controller.retryInventory)
                            .buttonStyle(ControlPillButtonStyle(wide: true))
                            .foregroundStyle(.tint)
                            .help(Text(error.localizationKey))
                    }
                }
                .padding(.trailing, error.retryable ? 0 : 10)
            } else if controller.isLoadingInventory {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("applications.loading"))
                    .padding(.trailing, 10)
            }
        } else if let hint = controller.hintedApplication {
            HStack(spacing: 8) {
                Text("app_pill.hint \(hint.name)").foregroundStyle(.secondary)
                Button("app_pill.switch") { controller.select(hint.id) }
                    .buttonStyle(ControlPillButtonStyle(wide: true))
                    .foregroundStyle(.tint)
                    .help(Text("application.context.foreground_hint"))
            }
            .padding(.leading, 6)
        } else if controller.selectedIsBehindAnotherApplication {
            HStack(spacing: 8) {
                Label("app_pill.not_in_front", symbol: DesktopApplicationPresence.background.pillSystemImage)
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.secondary)
                Button("app_pill.open", action: controller.bringSelectedApplicationForward)
                    .buttonStyle(ControlPillButtonStyle(wide: true))
                    .foregroundStyle(.tint)
            }
        } else {
            let presence = controller.selectedPresence
            let opens = presence == .notRunning || presence == .background
            HStack(spacing: 8) {
                Label(presence.localizationKey, symbol: presence.pillSystemImage)
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.secondary)
                if opens {
                    Button("app_pill.open", action: controller.bringSelectedApplicationForward)
                        .buttonStyle(ControlPillButtonStyle(wide: true))
                        .foregroundStyle(.tint)
                }
            }
            // A trailing button brings its own hover padding; plain text needs it here.
            .padding(.trailing, opens ? 0 : 10)
        }
    }

    private var selection: Binding<String?> {
        Binding(
            get: { controller.selectedApplicationID },
            set: { if let id = $0 { controller.select(id) } }
        )
    }

    private func run(_ action: ApplicationPillAction) {
        switch action {
        case .relaunch: controller.launch(relaunch: true)
        case .terminate: controller.terminate()
        case .reset: controller.reset()
        case .uninstall: controller.uninstall()
        }
    }
}

/// Lifecycle actions in the pill's menu; each asks before running.
enum ApplicationPillAction: String, CaseIterable, Identifiable {
    case relaunch
    case terminate
    case reset
    case uninstall

    var id: Self { self }

    var menuTitle: LocalizedStringResource {
        switch self {
        case .relaunch: "app_pill.relaunch"
        case .terminate: "app_pill.terminate"
        case .reset: "app_pill.reset"
        case .uninstall: "app_pill.uninstall"
        }
    }

    var systemImage: String {
        switch self {
        case .relaunch: "trail.restart"
        case .terminate: "xmark.square"
        case .reset: "arrow.counterclockwise"
        case .uninstall: "trash"
        }
    }

    var confirm: LocalizedStringResource {
        switch self {
        case .relaunch: "app_pill.relaunch.confirm"
        case .terminate: "app_pill.terminate.confirm"
        case .reset: "app_pill.reset.confirm"
        case .uninstall: "app_pill.uninstall.confirm"
        }
    }

    var isDestructive: Bool { self == .reset || self == .uninstall }

    func title(_ name: String) -> LocalizedStringResource {
        switch self {
        case .relaunch: "app_pill.relaunch.title \(name)"
        case .terminate: "app_pill.terminate.title \(name)"
        case .reset: "app_pill.reset.title \(name)"
        case .uninstall: "app_pill.uninstall.title \(name)"
        }
    }

    var message: LocalizedStringResource {
        switch self {
        case .relaunch: "app_pill.relaunch.message"
        case .terminate: "app_pill.terminate.message"
        case .reset: "app_pill.reset.message"
        case .uninstall: "app_pill.uninstall.message"
        }
    }
}

extension ApplicationLifecycleOperation {
    /// An install and a link report over the device instead: neither is about the pill's app.
    var reportsInPill: Bool { self != .install && self != .openURL }

    /// "Relaunching…" for the pill's own app; "Opening Example App…" when it acts on another.
    func busyTitle(_ name: String?) -> LocalizedStringResource {
        switch self {
        case .select: "app_pill.busy.select \(name ?? "")"
        case .install: "app_pill.busy.install"
        case .uninstall: "app_pill.busy.uninstall"
        case .launch, .activate:
            if let name { "app_pill.busy.launch \(name)" } else { "app_pill.busy.launch" }
        case .relaunch: "app_pill.busy.relaunch"
        case .terminate: "app_pill.busy.terminate"
        case .reset: "app_pill.busy.reset"
        case .clearData: "app_pill.busy.clear_data"
        case .openURL: "app_pill.busy.open_url"
        }
    }
}

extension DesktopApplicationPresence {
    var pillSystemImage: String {
        switch self {
        case .background: "trail.in-background"
        case .obscured: "rectangle.stack"
        case .notRunning: "trail.stop"
        case .foreground: "circle.fill"
        case .unknown: "questionmark.circle"
        }
    }
}

/// The app's real icon at `size`, or the generic app glyph while it loads.
struct ApplicationIcon: View {
    let icon: DesktopApplicationIcon?
    let size: CGFloat

    /// A menu row's icon: the app's, rounded like the pill's, or the generic app symbol.
    static func menuImage(_ icon: DesktopApplicationIcon?, size: CGFloat = 16) -> NSImage {
        guard let icon, let source = NSImage(data: icon.data) else {
            return DeviceSymbol.menuImage("trail.no-app") ?? NSImage()
        }
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: size * 0.225, yRadius: size * 0.225).addClip()
            source.draw(in: rect)
            return true
        }
    }
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(symbol: "trail.no-app")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size * 0.225, style: .continuous))
        .task(id: icon?.revision) {
            image = icon.flatMap { icon in
                guard let image = NSImage(data: icon.data) else { return nil }
                // A menu label may hand the NSImage to native menu chrome, which reads its point
                // size instead of the SwiftUI frame; high-resolution launcher assets stay compact.
                image.size = NSSize(width: size, height: size)
                return image
            }
        }
        .accessibilityHidden(true)
    }
}
