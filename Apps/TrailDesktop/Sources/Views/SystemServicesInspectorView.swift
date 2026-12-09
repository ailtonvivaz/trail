import SwiftUI
import TrailClient

/// Where the Info inspector pushes the services screen.
enum SystemServicesRoute: Hashable {
    case detail
}

/// Info › "System services": one line with how many are off, opening the full list.
struct SystemServicesSection: View {
    let controller: SimulatorServicesController

    var body: some View {
        Section("services.section_title") {
            NavigationLink(value: SystemServicesRoute.detail) {
                LabeledContent("services.row") {
                    HStack(spacing: 6) {
                        if controller.profile?.notices.isEmpty == false {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                                .accessibilityLabel(Text("settings.platforms.status.needs_attention"))
                        }
                        summary.foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("services.row")
        }
    }

    private var summary: Text {
        switch controller.offCount {
        case 0: Text("services.summary.all_on")
        case controller.listedFeatures.count: Text("services.summary.all_off")
        default: Text("services.summary.off \(controller.offCount)")
        }
    }
}

/// The pushed screen: every service, a toggle each, ordered from what the selected app most likely
/// uses to what it least likely does. The back button returns to Info, as Logs and Network do.
struct SystemServicesDetail: View {
    @Bindable var controller: SimulatorServicesController
    let applicationName: String?
    @Binding var path: [SystemServicesRoute]
    @State private var confirmsWidgetRemoval = false

    var body: some View {
        Form {
            Section {
                Button("inspector.info", systemImage: "chevron.backward") { path.removeAll() }
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.escape, modifiers: [])
                    .accessibilityIdentifier("services.detail.close")
            }

            if let notice = runningNotice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }

            Section {
                HStack {
                    Button("services.turn_all_on") { controller.setAll(on: true) }
                        .disabled(controller.offCount == 0 || controller.isChanging)
                    Button("services.turn_all_off") { controller.setAll(on: false) }
                        .disabled(controller.everythingOff || controller.isChanging)
                }
            } footer: {
                Text("services.footer").font(.callout).foregroundStyle(.secondary)
            }

            ForEach(controller.sections) { section in
                Section {
                    ForEach(section.features, id: \.id) { feature in
                        featureRow(feature)
                    }
                } header: {
                    sectionTitle(section.use)
                } footer: {
                    if let footer = sectionFooter(section.use) {
                        Text(footer).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationBarBackButtonHidden()
        .alert(widgetRemovalTitle, isPresented: $confirmsWidgetRemoval) {
            Button("action.cancel", role: .cancel) {}
            Button("services.widgets.remove") { controller.removeAppleWidgets() }
        } message: {
            Text("services.widgets.confirm_message")
        }
        .accessibilityIdentifier("services.detail")
    }

    // MARK: Rows

    @ViewBuilder
    private func featureRow(_ feature: TrailSimulatorFeature) -> some View {
        let presentation = SimulatorFeaturePresentation(feature.id)
        PendingToggle(
            isOn: controller.isOn(feature),
            pending: controller.pendingSwitches[feature.id],
            set: { controller.setFeature(feature, on: $0) }
        ) {
            VStack(alignment: .leading, spacing: 2) {
                SimulatorFeatureLabel(
                    title: presentation.title,
                    caption: caption(for: feature, presentation: presentation),
                    systemImage: presentation.systemImage,
                    warns: controller.notice(for: feature) != nil
                )
                if feature.id == SimulatorFeaturePresentation.widgets, controller.isOn(feature) {
                    widgetsAction
                }
            }
        }
        .disabled(controller.isChanging)
        .help(controller.declaredEvidence[feature.id].map { Text("services.declares \($0)") } ?? Text(verbatim: ""))
        .accessibilityIdentifier("services.feature.\(feature.id)")

    }

    private func caption(
        for feature: TrailSimulatorFeature,
        presentation: SimulatorFeaturePresentation
    ) -> LocalizedStringResource {
        if let notice = controller.notice(for: feature) {
            return switch notice.origin {
            case .action: "services.notice.action \(notice.evidence)"
            case .application: "services.notice.application \(notice.evidence)"
            }
        }
        if feature.id == SimulatorFeaturePresentation.widgets {
            switch controller.homeLayout?.pending {
            case .clearAppleWidgets: return "services.widgets.pending_clear"
            case .restore: return "services.widgets.pending_restore"
            case nil: break
            }
        }
        if controller.isOn(feature), let enablement = controller.enablement(of: feature), enablement.reason != "user" {
            return "services.on_because \(enablement.reason)"
        }
        return presentation.effect
    }

    /// A quiet text button under the widgets row: save what Apple's sample widgets hold, undo a
    /// removal still waiting for the boot, or put them back.
    @ViewBuilder
    private var widgetsAction: some View {
        if let layout = controller.homeLayout {
            Group {
                if layout.pending != nil {
                    Button("services.widgets.undo") { controller.cancelHomeChange() }
                } else if let count = layout.appleWidgets, count > 0 {
                    Button {
                        confirmsWidgetRemoval = true
                    } label: {
                        if let bytes = layout.appleWidgetsFootprintBytes, bytes >= 1_048_576 {
                            Text("services.widgets.save \(Int(bytes / 1_048_576))")
                        } else {
                            Text("services.widgets.save_memory")
                        }
                    }
                } else if layout.canRestore {
                    Button("services.widgets.restore") { controller.restoreAppleWidgets() }
                }
            }
            .buttonStyle(.link)
            .font(.caption)
            .padding(.leading, 26)
            .disabled(controller.isChanging)
            .accessibilityIdentifier("services.widgets.action")
        }
    }

    private var widgetRemovalTitle: Text {
        Text("services.widgets.confirm_title \(controller.homeLayout?.appleWidgets ?? 0)")
    }

    // MARK: Sections

    private func sectionTitle(_ use: TrailSimulatorFeatureUse?) -> Text {
        let app = applicationName ?? ""
        return switch use {
        case nil: Text("services.row")
        case .uses: Text("services.section.uses \(app)")
        case .mayUse: Text("services.section.may_use \(app)")
        case .doesNotUse: Text("services.section.does_not_use \(app)")
        case .device: Text("info.device")
        }
    }

    private func sectionFooter(_ use: TrailSimulatorFeatureUse?) -> LocalizedStringResource? {
        switch use {
        case .uses: "services.footer.uses"
        case .mayUse: "services.footer.may_use"
        case .doesNotUse: "services.footer.does_not_use"
        case .device, nil: nil
        }
    }

    private var runningNotice: LocalizedStringResource? {
        switch controller.state?.condition {
        case .unsupportedRuntime: "services.notice.unsupported_runtime \(controller.state?.runtimeBuild ?? "")"
        case .foreignOverrides: "services.notice.foreign_overrides"
        case .ineffective: "services.notice.ineffective"
        default: nil
        }
    }
}

/// Icon, name and a one-line caption, the way the inspector's other lists label a row.
struct SimulatorFeatureLabel: View {
    let title: LocalizedStringResource
    let caption: LocalizedStringResource
    let systemImage: String
    let warns: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: warns ? "exclamationmark.circle.fill" : systemImage)
                .foregroundStyle(warns ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .frame(width: 18)
                .accessibilityLabel(Text("settings.platforms.status.needs_attention"))
                .accessibilityHidden(!warns)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// How a catalog feature reads in the inspector. The catalog carries identifiers only; names,
/// captions and symbols are the Desktop's, in the String Catalog.
struct SimulatorFeaturePresentation {
    static let widgets = "widgets-live-activities"
    static let wallpaper = "wallpaper"

    let id: String

    init(_ id: String) {
        self.id = id
    }

    // The key is built as a String first: an interpolated localization literal would make the key
    // "services.feature.%@" and show the raw key instead of the translation.
    var title: LocalizedStringResource { Self.resource(key: "services.feature.\(id)") }
    var effect: LocalizedStringResource { Self.resource(key: "services.feature.\(id).effect") }

    private static func resource(key: String) -> LocalizedStringResource {
        LocalizedStringResource(String.LocalizationValue(stringLiteral: key))
    }

    var systemImage: String {
        switch id {
        case "push": "bell.badge"
        case "universal-links": "link"
        case "widgets-live-activities": "square.grid.2x2"
        case "photos-library": "photo.on.rectangle"
        case "safari-browsing": "safari"
        case "contacts": "person.2"
        case "calendar-reminders": "calendar"
        case "wallet-apple-pay": "creditcard"
        case "tracking-transparency": "hand.raised"
        case "storekit": "cart"
        case "health-home-fitness": "heart"
        case "game-center": "gamecontroller"
        case "icloud-sync": "icloud"
        case "apple-account": "person.crop.circle"
        case "maps-apple": "map"
        case "now-playing": "play.circle"
        case "siri-intelligence": "sparkles"
        case "spotlight": "magnifyingglass"
        case "keyboard-intelligence": "keyboard"
        case "family-screen-time": "person.3"
        case "app-attest": "checkmark.shield"
        case "calling-callkit": "phone"
        case "wallpaper": "photo.artframe"
        default: "gearshape"
        }
    }
}
