import SwiftUI
import TrailMirror

/// The selected app's traffic: the interception switch and its proxy on top, the requests below,
/// search and filters in a bar at the bottom. A request opens its details by push.
struct NetworkInspectorView: View {
    @Bindable var controller: NetworkController
    let applicationID: String?
    var reactNative: ReactNativeController?
    var showApplications: (() -> Void)?

    /// Requests that arrived on top while the person was scrolled down, out of sight.
    @State private var unseenCount = 0
    @State private var awayFromTop = false
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var scope: NetworkScope = .all
    @State private var methods: Set<String> = []

    var body: some View {
        // Rows are value links, so the destination is declared `for:` and the path mirrors the
        // controller's selection (an `item:` destination never receives a value link's push).
        NavigationStack(path: detailPath) {
            root
                .navigationDestination(for: String.self) { id in
                    if let flow = controller.flows.first(where: { $0.id == id }) {
                        NetworkFlowDetailView(flow: flow, readBody: controller.readBody) { controller.selectFlow(nil) }
                    } else {
                        ContentUnavailableView("network.flow.gone", symbol: "trail.network")
                    }
                }
        }
        .onExitCommand {
            if controller.selectedFlowID != nil {
                controller.selectFlow(nil)
            } else if !controller.query.isEmpty {
                controller.query = ""
            }
        }
    }

    private var detailPath: Binding<[String]> {
        Binding(
            get: { controller.selectedFlowID.map { [$0] } ?? [] },
            set: { controller.selectFlow($0.last) }
        )
    }

    @ViewBuilder
    private var root: some View {
        if applicationID == nil {
            ContentUnavailableView {
                Label("network.requires_application", symbol: "trail.no-app")
            } description: {
                Text("network.requires_application_description")
            } actions: {
                if let showApplications {
                    Button("network.open_applications", action: showApplications)
                }
            }
        } else {
            switch controller.presentationState {
            case let .unavailable(error):
                errorContent(title: "network.capability_unavailable", error: error, systemImage: "nosign")
            case let .failed(error):
                errorContent(title: "network.failed", error: error, systemImage: "trail.warning")
            default:
                Form {
                    if controller.usesJavaScriptSource {
                        javaScriptSourceSection
                    } else {
                        interceptionSection
                    }
                    if controller.offersCondition, !controller.usesDebugSource {
                        NetworkConditionSection(
                            availability: controller.conditionAvailability,
                            controller: controller.networkCondition
                        )
                    }
                    if showsTraffic { trafficSection }
                }
                .formStyle(.grouped)
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top > 24
                } action: { _, away in
                    awayFromTop = away
                    if !away { unseenCount = 0 }
                }
                .onChange(of: controller.flows.first?.id) { previousNewest, _ in
                    // New requests enter on top: count those above what was the newest.
                    guard awayFromTop, let previousNewest,
                          let arrived = controller.flows.firstIndex(where: { $0.id == previousNewest })
                    else { return }
                    unseenCount += arrived
                }
                .overlay(alignment: .top) {
                    // Scrolled down, one click back to the top, where the capture and condition
                    // controls are and new requests arrive.
                    if awayFromTop {
                        ScrollJumpButton(
                            edge: .top,
                            count: unseenCount,
                            edgeTitle: "scroll_jump.top",
                            countTitle: { LocalizedStringResource("network.new_count \($0)") }
                        ) {
                            withAnimation { scrollPosition.scrollTo(edge: .top) }
                            unseenCount = 0
                        }
                        .padding(.top, 8)
                        .help(Text("scroll_jump.top_help"))
                        .accessibilityIdentifier("network.scroll_top")
                    }
                }
                .animation(.default, value: awayFromTop)
                .safeAreaBar(edge: .bottom) {
                    if showsTraffic && !controller.flows.isEmpty { filterBar }
                }
            }
        }
    }

    private var isIntercepting: Bool { controller.trafficState?.isActive == true }

    private var showsTraffic: Bool {
        switch controller.presentationState {
        case .intercepting, .reconnecting, .inactive: isIntercepting
        default: false
        }
    }

    // MARK: Traffic

    private var interceptionSection: some View {
        Section {
            PendingToggle(
                isOn: isIntercepting,
                pending: pendingInterception,
                set: { on in Task { on ? await controller.startTraffic() : await controller.stopTraffic() } }
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    if controller.usesIOSInspection {
                        Text("network.traffic.inspect_http")
                    } else {
                        Text("network.traffic.intercept")
                    }
                    if let applicationID {
                        Text(verbatim: applicationID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .disabled(isIntercepting ? !controller.canStop : !controller.canStart)

            if pendingInterception == nil, let progress = progressTitle {
                LabeledContent {
                    ProgressView().controlSize(.small)
                } label: {
                    Text(progress).foregroundStyle(.secondary)
                }
            }

            if controller.presentationState == .requiresRelaunch {
                // The message takes the rest of the row, leading, so a narrow inspector never
                // centers it beside the button.
                HStack {
                    Label("network.reattach.required", symbol: "trail.warning-fill")
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("network.reattach.button") {
                        Task { await controller.confirmRelaunchAndAttach() }
                    }
                }
            }

            if case let .reconnecting(attempt) = controller.presentationState {
                Label("network.status.reconnecting \(attempt)", symbol: "trail.reconnect")
                    .foregroundStyle(.orange)
            }

            if case let .inactive(intercepting) = controller.presentationState {
                Label(
                    intercepting ? "network.inactive_intercepting" : "network.inactive",
                    symbol: intercepting ? "trail.intercepting" : "trail.pause"
                )
                .foregroundStyle(.secondary)
            }

            if isIntercepting, let state = controller.trafficState {
                if let proxy = state.proxy {
                    LabeledContent("network.traffic.proxy") {
                        Text(verbatim: proxy).textSelection(.enabled)
                    }
                }
                if let installed = state.caInstalled {
                    LabeledContent("network.certificate") {
                        if installed {
                            Label("network.certificate.installed", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                        } else {
                            Label("network.certificate.missing", symbol: "trail.warning-fill")
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        } footer: {
            if controller.usesDebugSource {
                if controller.usesIOSInspection {
                    Text("network.traffic.inspect_http_detail")
                } else {
                    Text("network.traffic.debug")
                }
            } else if isIntercepting, controller.trafficState?.source == .instance {
                Text(controller.platform == .iOS ? "instance.network.ios" : "instance.network.android")
            } else {
                Text(isIntercepting ? "network.traffic.footer_on" : "network.traffic.footer_off")
            }
        }
    }

    /// With Metro the source is automatic: no switch, proxy or certificate,
    /// and the origin is always stated so nobody mistakes it for the proxy capture.
    private var javaScriptSourceSection: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("network.source.metro")
                    if let endpoint = sourceEndpoint {
                        Group {
                            if let version = sourceVersion {
                                Text("network.source.metro.detail_version \(endpoint) \(version)")
                            } else {
                                Text("network.source.metro.detail \(endpoint)")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .textSelection(.enabled)
                    }
                }
            } icon: {
                Image(systemName: "curlybraces")
            }

            // Read every few seconds for the app, so a debugger taking it mid-traffic shows here too.
            if reactNative?.status?.isDisplaced == true || controller.reactNative?.isDisplaced == true {
                ReactNativeDisplacedRow {
                    if await reactNative?.reconnect() == true { await controller.retry() }
                }
            }

            if let progress = progressTitle {
                LabeledContent {
                    ProgressView().controlSize(.small)
                } label: {
                    Text(progress).foregroundStyle(.secondary)
                }
            }

            if controller.trafficState?.verified == false {
                Label("network.source.metro.reconnecting", symbol: "trail.reconnect")
                    .foregroundStyle(.orange)
            }
        } footer: {
            Text("network.source.metro.footer")
        }
    }

    private var sourceEndpoint: String? {
        controller.trafficState?.inspectorEndpoint ?? controller.reactNative?.metro
    }

    private var sourceVersion: String? {
        controller.trafficState?.reactNativeVersion ?? controller.reactNative?.reactNativeVersion
    }

    /// Where the interception switch is headed while the daemon starts or stops it.
    private var pendingInterception: Bool? {
        switch controller.presentationState {
        case .starting: true
        case .stopping: false
        default: nil
        }
    }

    private var progressTitle: LocalizedStringResource? {
        switch controller.presentationState {
        case .idle, .loading: "network.loading"
        case .starting: "network.starting"
        case .stopping: "network.stopping"
        default: nil
        }
    }

    // MARK: Traffic

    private var shownFlows: [DesktopNetworkFlow] {
        controller.filteredFlows
            .filter { scope.includes($0) }
            .filter { flow in methods.isEmpty || methods.contains(flow.method?.uppercased() ?? "") }
    }

    @ViewBuilder
    private var trafficSection: some View {
        let shown = shownFlows
        Section {
            if controller.droppedEventCount > 0 {
                let count = controller.droppedEventCount
                Label("network.dropped \(count)", symbol: "trail.warning-fill")
                    .foregroundStyle(.orange)
            }
            if controller.capability?.isDegraded == true {
                Label("network.degraded", symbol: "trail.info")
                    .foregroundStyle(.secondary)
            }
            if controller.flows.isEmpty {
                ContentUnavailableView(
                    "network.empty",
                    symbol: "trail.network",
                    description: Text("network.empty_description")
                )
                // A grouped Form row keeps its content's own width, leading: fill it to center.
                .frame(maxWidth: .infinity)
            } else if shown.isEmpty {
                ContentUnavailableView.search(text: controller.query)
                    .frame(maxWidth: .infinity)
            } else {
                ForEach(shown) { flow in
                    NavigationLink(value: flow.id) { NetworkFlowRow(flow: flow) }
                        .accessibilityIdentifier("network.flow.\(flow.id)")
                        .contextMenu {
                            if let url = flow.url {
                                Button("network.copy.url", symbol: "trail.deep-links") { NetworkPasteboard.copy(url) }
                            }
                            if let command = flow.cURLCommandWithoutBody {
                                Button("network.copy.curl_without_body", symbol: "trail.command-line") {
                                    NetworkPasteboard.copy(command)
                                }
                            }
                        }
                }
            }
        } header: {
            HStack {
                Text("network.requests")
                Spacer()
                if !controller.flows.isEmpty {
                    Group {
                        if shown.count == controller.flows.count {
                            Text(controller.flows.count, format: .number)
                        } else {
                            Text("network.requests.count \(shown.count) \(controller.flows.count)")
                        }
                    }
                    .monospacedDigit()
                    Button("network.clear", systemImage: "trash") {
                        Task { await controller.clear() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("network.clear")
                    .keyboardShortcut("k", modifiers: .command)
                }
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            FilterSearchField(prompt: "network.search", text: $controller.query)
                .accessibilityIdentifier("network.search")
            Menu {
                Picker("network.filter.show", selection: $scope) {
                    ForEach(NetworkScope.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Section("network.filter.method") {
                    ForEach(["GET", "POST", "PUT", "PATCH", "DELETE"], id: \.self) { method in
                        Toggle(isOn: Binding(
                            get: { methods.contains(method) },
                            set: { if $0 { methods.insert(method) } else { methods.remove(method) } }
                        )) {
                            Text(verbatim: method)
                        }
                    }
                }
                if scope != .all || !methods.isEmpty {
                    Divider()
                    Button("network.filter.clear") {
                        scope = .all
                        methods = []
                    }
                }
            } label: {
                Image(systemName: scope == .all && methods.isEmpty
                    ? "line.3.horizontal.decrease.circle"
                    : "line.3.horizontal.decrease.circle.fill")
                    .accessibilityLabel(Text("network.filter"))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("network.filter.help")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func errorContent(
        title: LocalizedStringResource,
        error: PresentationError,
        systemImage: String
    ) -> some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                Image(symbol: systemImage)
            }
        } description: {
            Text(error.localizationKey)
        } actions: {
            // A failed read that opens the tab tries again by itself; the button is for what the
            // user started (the capture) and for a capture that ended.
            if error.retryable, !controller.recoversByItself {
                Button("action.retry") {
                    Task { await controller.retry() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private enum NetworkScope: String, CaseIterable, Identifiable {
    case all, errors, slow

    var id: Self { self }

    /// A request taking a second or more counts as slow.
    private static let slowMilliseconds: Double = 1_000

    var title: LocalizedStringResource {
        switch self {
        case .all: "network.filter.all"
        case .errors: "network.filter.errors"
        case .slow: "network.filter.slow"
        }
    }

    func includes(_ flow: DesktopNetworkFlow) -> Bool {
        switch self {
        case .all: true
        case .errors: (flow.failure != nil && flow.failure?.kind != .cancelled) || (flow.status ?? 0) >= 400
        case .slow: (flow.durationMilliseconds ?? 0) >= Self.slowMilliseconds
        }
    }
}
