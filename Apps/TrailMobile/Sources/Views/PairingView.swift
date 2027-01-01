import Accessibility
import SwiftUI
import TrailAppUI
import TrailClient
import TrailMirror
import UIKit

/// Pairing with a Mac, always a sheet over the device list (one flow for the
/// first Mac and any other); closed with no Mac paired, the empty list behind offers it again.
/// The nearby list, QR scanner and pairing links each lead into their own steps.
struct PairingView: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scanning = false
    /// The height what is shown needs (`PairingSheetHeight`): the Macs, or a step.
    @State private var sheetHeight: CGFloat = 0
    /// The sheet is the centered form (regular width): its height is the form's own
    /// (`FormSheetHeight`), and detents stay out of it.
    @State private var isFormSheet = false

    /// A pairing step shows in this sheet, in place of the Macs.
    private var showsStep: Bool { store.pairing.isInFlight }

    var body: some View {
        content
            .background(Color(.systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if showsStep {
                    PairingStepToolbar()
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .cancel) { store.dismissPairing() }
                    }
                }
            }
            .sheet(isPresented: $scanning) {
                PairingScannerView { store.scanned($0) }
            }
            // As tall as what shows: the Macs, or the step.
            .onPreferenceChange(PairingSheetHeight.self) { measured in
                // A step not measured yet says 0: the sheet keeps its height until it is.
                guard measured > 0 else { return }
                withAnimation(reduceMotion ? nil : .smooth) { sheetHeight = measured }
            }
            .animatedPresentationDetent(showsStep && !isFormSheet ? stepDetent : .large)
            .background(FormSheetHeight(height: sheetHeight) { isFormSheet = $0 })
            .presentationSizing(.form)
            .presentationDragIndicator(showsStep ? .hidden : .automatic)
            .interactiveDismissDisabled(showsStep)
            .animation(reduceMotion ? nil : .smooth, value: store.pairing)
            .animation(reduceMotion ? nil : .smooth, value: store.nearbySearch)
            // The end of the pairing, said once: paired, or it failed (a refusal, a mismatch, an
            // unreachable Mac). The QR read before has its own, lighter one (the scanner).
            .mobileHaptic(trigger: store.pairing) { _, new in
                switch new {
                case .paired: MobileFeedback.success
                case .failed: MobileFeedback.failure
                default: nil
                }
            }
            // Looking for Macs starts with the screen: the first time, iOS asks for Local Network
            // right here, where the reason is on screen.
            .task {
                if store.nearbySearch == .notStarted { store.startNearbySearch() }
            }
            #if DEBUG
            // `-TrailMobilePresent scanner`: the scanner opens once, as the app presents it.
            .task {
                guard store.debugOpensScanner else { return }
                store.debugOpensScanner = false
                scanning = true
            }
            #endif
    }

    private var stepDetent: PresentationDetent {
        if case .nearby(_, .entering) = store.pairing { return .large }
        if case .nearby(_, .verifying) = store.pairing { return .large }
        // Until the step is measured the sheet stays whole, then goes to the step's height in one
        // move (never through a guessed height in between).
        if dynamicTypeSize.isAccessibilitySize || sheetHeight == 0 { return .large }
        return .height(sheetHeight)
    }

    /// The Macs to pair with, or the step of the pairing in flight in their place.
    @ViewBuilder
    private var content: some View {
        if showsStep {
            PairingStep()
        } else if store.nearbySearch == .denied {
            LocalNetworkOff()
        } else {
            PairingWelcome(scan: { scanning = true })
        }
    }
}

/// The bar of a pairing step: the X that ends the pairing, or the check once paired.
private struct PairingStepToolbar: ToolbarContent {
    @Environment(MobileStore.self) private var store

    var body: some ToolbarContent {
        if case .paired = store.pairing {
            ToolbarItem(placement: .confirmationAction) {
                Button(role: .confirm) { store.dismissPairing() }
                    .buttonStyle(.glassProminent)
            }
        } else {
            ToolbarItem(placement: .cancellationAction) {
                Button(role: .cancel) { store.dismissPairing() }
            }
        }
    }
}

/// The step of the selected pairing method, in place of the list.
private struct PairingStep: View {
    @Environment(MobileStore.self) private var store

    var body: some View {
        switch store.pairing {
        case .searching, .found:
            // The sheet is on its way out.
            Color.clear
        case .nearby(let macName, let step):
            NearbyPairingStage(macName: macName, step: step)
        case let .confirmLink(macName, fingerprint):
            PairingStage(link: .asking, title: "pairing.link.title \(macName)", message: "pairing.link.message") {
                VStack(spacing: 4) {
                    Text("pairing.link.fingerprint")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(verbatim: Self.formattedFingerprint(fingerprint))
                        .font(.footnote.monospaced())
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
                .padding()
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
            } actions: {
                Button { store.confirmPendingLink() } label: { Text("pairing.link.pair").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
            }
        case let .awaitingConfirmation(macName, code, codeConfirmed):
            let comparing = code != nil && !codeConfirmed
            PairingStage(
                link: comparing ? .comparing : .waiting,
                title: comparing ? "pairing.compare.title" : "pairing.confirm.title",
                message: comparing ? "pairing.compare.message \(macName)" : "pairing.confirm.description \(macName) \(ThisDevice.model)"
            ) {
                VStack(spacing: 16) {
                    if let code {
                        PairingCode(code: code)
                        if codeConfirmed {
                            Text("pairing.confirm.code_hint")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    if !comparing {
                        Text(code == nil ? "pairing.confirm.sending" : "pairing.confirm.waiting")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } actions: {
                if comparing {
                    Button { store.confirmCodesMatch() } label: { Text("pairing.compare.match").frame(maxWidth: .infinity) }
                        .buttonStyle(.glassProminent)
                    Button(role: .destructive) { store.declineCodes() } label: {
                        Text("pairing.compare.mismatch").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                } else {
                    #if DEBUG
                    if store.isSample {
                        Button { store.confirmPairingOnMac() } label: { Text("pairing.confirm.title").frame(maxWidth: .infinity) }
                            .buttonStyle(.glassProminent)
                    }
                    #endif
                }
            }
        case let .paired(macName, hostID):
            PairingStage(
                link: .connected,
                title: "pairing.paired.title \(macName)",
                message: "pairing.paired.description"
            ) {
                PairedDevicesSummary(hostID: hostID)
            } actions: {
                EmptyView()
            }
        case let .failed(failure):
            PairingStage(link: .failed, title: failure.title, message: failure.message, focusTitle: true) {
                EmptyView()
            } actions: {
                if store.isNearbyPairing {
                    nearbyRecovery(failure)
                } else if store.canRetryPairing {
                    Button { store.retryPairing() } label: { Text("action.retry").frame(maxWidth: .infinity) }
                        .buttonStyle(.glassProminent)
                }
            }
        }
    }

    @ViewBuilder
    private func nearbyRecovery(_ failure: PairingFailure) -> some View {
        Group {
            switch failure {
            case .nearbyUncertain:
                Button { store.reconcileNearbyPairing() } label: {
                    Text("pairing.nearby.checkRequest").frame(maxWidth: .infinity)
                }
            case .nearbyExpired where store.canRetryPairing:
                Button { store.retryPairing() } label: {
                    Text("pairing.nearby.newCode").frame(maxWidth: .infinity)
                }
            default:
                Button { store.restartPairing() } label: {
                    Text("pairing.nearby.startOver").frame(maxWidth: .infinity)
                }
            }
        }
        .buttonStyle(.glassProminent)
    }

    /// Groups the complete fingerprint across two rows at the default text size.
    private static func formattedFingerprint(_ fingerprint: String) -> String {
        let characters = Array(fingerprint)
        return stride(from: 0, to: characters.count, by: 32).map { row in
            let end = min(row + 32, characters.count)
            return stride(from: row, to: end, by: 4).map { start in
                String(characters[start ..< min(start + 4, end)])
            }.joined(separator: " ")
        }.joined(separator: "\n")
    }
}

private struct NearbyPairingStage: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var suspended = false
    let macName: String
    let step: NearbyPairingStep

    var body: some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .background {
                    suspended = true
                    store.suspendNearbyPairing()
                } else if phase == .active, suspended {
                    store.resumeNearbyPairing()
                    suspended = false
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .contacting, .reconciling:
            PairingStage(
                link: .waiting, title: "pairing.nearby.connect.title \(macName)",
                message: step == .contacting ? "pairing.confirm.sending" : "pairing.nearby.checking",
                focusTitle: true
            ) {
                ProgressView().accessibilityHidden(true)
            } actions: {
                EmptyView()
            }
        case .entering, .verifying:
            if !suspended && scenePhase != .background {
                NearbyPairingEntry(macName: macName, step: step)
                    .privacySensitive()
                    .opacity(scenePhase == .active ? 1 : 0)
                    .transition(.identity)
            }
        case .waiting:
            PairingStage(
                link: .waiting,
                title: "pairing.confirm.title",
                message: "pairing.confirm.description \(macName) \(ThisDevice.model)",
                focusTitle: true
            ) {
                Text("pairing.confirm.waiting")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } actions: {
                EmptyView()
            }
        }
    }
}

/// The entry lives only for the visible editing step. The field and Verify share one submission.
private struct NearbyPairingEntry: View {
    @Environment(MobileStore.self) private var store
    @State private var text = ""
    @State private var feedback: LocalizedStringResource?
    let macName: String
    let step: NearbyPairingStep

    private var canSubmit: Bool { step != .verifying && text.count == NearbyPairingCodeInput.length }

    var body: some View {
        PairingStage(
            link: .entering,
            title: "pairing.nearby.enter.title",
            message: "pairing.nearby.enter.message \(macName)"
        ) {
            VStack(spacing: 8) {
                NearbyPairingCodeField(
                    text: Binding(get: { text }, set: {
                        text = $0
                        feedback = nil
                    }),
                    enabled: step != .verifying,
                    onInvalid: { report("pairing.nearby.invalid") },
                    onSubmit: submit
                )
                if let feedback {
                    Text(feedback)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            }
        } actions: {
            Button(action: submit) {
                HStack {
                    if step == .verifying { ProgressView().accessibilityHidden(true) }
                    Text(step == .verifying ? LocalizedStringResource("pairing.nearby.verifying") : "pairing.nearby.verify")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .disabled(!canSubmit)
        }
        .onChange(of: step, initial: true) { _, new in
            guard case .entering(let incorrect) = new else { return }
            text = ""
            if incorrect { report("pairing.nearby.incorrect") }
        }
        .onDisappear { text = "" }
    }

    private func submit() {
        guard canSubmit, case .nearby(_, .entering) = store.pairing else { return }
        feedback = nil
        store.verifyNearbyCode(text)
    }

    private func report(_ message: LocalizedStringResource) {
        feedback = message
        // Finish speaking the error even when the text field takes focus again.
        var announcement = AttributedString(String(localized: message))
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
    }
}

/// Local Network is off for the app: nothing finds or reaches a Mac, by any way of pairing, so the
/// screen says only that and where to turn it on. Back in the app, the search tries again by
/// itself (`MobileStore.appBecameActive`).
private struct LocalNetworkOff: View {
    @Environment(MobileStore.self) private var store

    var body: some View {
        ContentUnavailableView {
            Label("local_network.denied.title", symbol: "trail.wifi-off")
        } description: {
            Text("local_network.denied.message")
                .frame(maxWidth: 320)
        } actions: {
            Button("local_network.open_settings") { store.openAppSettings() }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
        }
    }
}

/// The first look: what pairing gives and the Macs nearby, which pair with a tap. The QR code and
/// the link sit together below the nearby list for when the Mac is not found; below them, a card
/// sends the Mac download page for anyone who has not installed Trail on the Mac yet.
private struct PairingWelcome: View {
    @Environment(MobileStore.self) private var store
    let scan: () -> Void
    @State private var contentHeight: CGFloat = 0
    @State private var topInset: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 12) {
                    Image(symbol: "trail.computer")
                        .font(.system(size: 64))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.tint)
                        .padding(.bottom, 4)
                        .accessibilityHidden(true)
                    Text(store.hosts.isEmpty ? "pairing.welcome.title" : "pairing.another.title")
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                    Text("pairing.welcome.body")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 8)

                NearbyMacs()

                VStack(spacing: 14) {
                    Text("pairing.other_ways")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("pairing.scanCode", symbol: "trail.scan-code", action: scan)
                    Button("pairing.paste", systemImage: "doc.on.clipboard") { store.pasteLink() }
                }
                .buttonStyle(.borderless)
                .font(.callout)

                // Share the download page if the computer doesn't have Trail Desktop yet.
                ShareLink(item: TrailMobileDistribution.macDownloadURL) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("pairing.get_mac")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("pairing.get_mac.detail")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "square.and.arrow.up")
                            .font(.body)
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                    .padding()
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
            }
            .padding(.horizontal)
            .padding(.bottom)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        // Handoff: a Mac on the same Apple ID offers the download page in Safari while this shows.
        .userActivity(NSUserActivityTypeBrowsingWeb) { activity in
            activity.isEligibleForHandoff = true
            activity.webpageURL = TrailMobileDistribution.macDownloadURL
        }
        // iOS 27 defaults the edge under the toolbar to hard; soft reads better.
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
        // The centered form sheet fits the Macs as it fits a step (`FormSheetHeight`).
        .preference(key: PairingSheetHeight.self, value: contentHeight > 0 ? (topInset + contentHeight).rounded(.up) : 0)
    }
}

/// The Macs announcing Trail on this network. A tap requests a code on the chosen Mac.
private struct NearbyMacs: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A Mac coming or going: slides in from the top, or only fades with Reduce Motion.
    private var rowTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("pairing.found.header")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 16)
            VStack(spacing: 0) {
                let nearby = store.nearbyMacs
                let macs = nearby.unpaired
                let paired = nearby.paired
                if macs.isEmpty && paired.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                            .frame(width: 32)
                        Text("pairing.searching.row")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding()
                } else {
                    ForEach(Array(macs.enumerated()), id: \.element.id) { index, mac in
                        if index > 0 { Divider().padding(.leading, 60) }
                        Button {
                            store.pairNearby(mac)
                        } label: {
                            HStack(spacing: 12) {
                                Image(symbol: "trail.computer")
                                    .font(.title2)
                                    .foregroundStyle(mac.nearbyAvailable ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                    .frame(width: 32)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: mac.name).foregroundStyle(.primary)
                                    NearbyMacHint(mac: mac)
                                }
                                Spacer()
                            }
                            .padding()
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .disabled(!mac.nearbyAvailable)
                        .transition(rowTransition)
                    }
                    // Paired already: at the end, dimmed, nothing to do with a tap.
                    ForEach(Array(paired.enumerated()), id: \.element.id) { index, mac in
                        if index > 0 || !macs.isEmpty { Divider().padding(.leading, 60) }
                        HStack(spacing: 12) {
                            Image(symbol: "trail.computer")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                                .frame(width: 32)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: mac.name).foregroundStyle(.secondary)
                                Text("pairing.nearby.paired")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "checkmark")
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                        .accessibilityElement(children: .combine)
                        .transition(rowTransition)
                    }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
            .animation(reduceMotion ? nil : .smooth, value: store.discoveredMacs)
            Text("pairing.remote_access_hint")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
    }
}

/// Whether this Mac accepts nearby pairing requests.
private struct NearbyMacHint: View {
    let mac: RemoteMac

    var body: some View {
        Text(mac.nearbyAvailable ? "pairing.nearby.available" : "pairing.nearby.hint")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

/// One step of pairing, centered: this device and the Mac with where the link between them stands,
/// what is happening, its details, and the actions at the bottom.
/// The standard bottom margin, only where nothing else (the safe area) holds the content off the
/// edge.
private struct BottomMarginWithoutSafeArea: ViewModifier {
    let bottomInset: CGFloat

    func body(content: Content) -> some View {
        if bottomInset > 0 { content } else { content.padding(.bottom) }
    }
}

extension View {
    /// A sheet with one detent whose change is animated. Swapping the only detent of a sheet for
    /// another jumps; a sheet moves between two detents it has when the selection changes. So the
    /// new detent joins the old one, the selection moves to it, and the old one leaves once the
    /// move ended (with both in place the sheet could be dragged between them).
    func animatedPresentationDetent(_ detent: PresentationDetent) -> some View {
        modifier(AnimatedPresentationDetent(target: detent))
    }
}

private struct AnimatedPresentationDetent: ViewModifier {
    let target: PresentationDetent
    /// Regular width: the centered form sheet, sized by `FittedFormSizing`. Detents mean nothing
    /// there, and a second one turns the form into a sheet at the bottom of the screen until it
    /// leaves (seen on iPad: the sheet dropped and came back to the center).
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var detents: Set<PresentationDetent>
    @State private var selection: PresentationDetent

    init(target: PresentationDetent) {
        self.target = target
        _detents = State(initialValue: [target])
        _selection = State(initialValue: target)
    }

    func body(content: Content) -> some View {
        content
            .presentationDetents(detents, selection: $selection)
            .task(id: target) {
                guard target != selection else { return }
                guard sizeClass != .regular, !reduceMotion else {
                    selection = target
                    detents = [target]
                    return
                }
                detents = [selection, target]
                // The sheet takes the new detent in before it is asked to move there.
                await Task.yield()
                withAnimation(.smooth) { selection = target }
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                detents = [target]
            }
    }
}

/// The centered form sheet's height (regular width), as tall as the step: the form's own size,
/// `preferredContentSize`, which UIKit animates with the sheet staying centered. A detent there
/// resizes the form from the bottom of the screen and centers it only at the end, and a
/// `PresentationSizing` is read again only when a detent changes. `height` 0 (not measured yet)
/// keeps the form as it is; a height taller than the window allows stops there and the content
/// scrolls. (`.fitted` sizing was tried: it measures once, when the sheet opens.) Says whether the sheet is that form (`isFormSheet`): a sheet at
/// the bottom of a compact screen follows its detent instead.
private struct FormSheetHeight: UIViewRepresentable {
    let height: CGFloat
    let isFormSheet: (Bool) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        let height = height
        let report = isFormSheet
        // After this update's layout: the sheet and its window are in place.
        DispatchQueue.main.async { coordinator.apply(height, in: view, report: report) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private var applied: CGFloat?
        private var reported: Bool?

        func apply(_ height: CGFloat, in view: UIView, report: (Bool) -> Void) {
            guard let window = view.window, let sheet = view.presentedController else { return }
            let isForm = window.traitCollection.horizontalSizeClass == .regular
            if reported != isForm {
                reported = isForm
                report(isForm)
            }
            guard isForm, height > 0 else { return }
            let room = window.bounds.height - window.safeAreaInsets.top - window.safeAreaInsets.bottom - 40
            let target = min(height, room)
            guard target != applied else { return }
            let size = CGSize(width: sheet.view.bounds.width, height: target)
            if applied == nil || UIAccessibility.isReduceMotionEnabled {
                sheet.preferredContentSize = size
            } else {
                // The container lays the form out again inside the animation: the size change
                // alone takes effect at the next layout, unanimated.
                let container = sheet.presentationController?.containerView
                UIView.animate(springDuration: 0.4, bounce: 0) {
                    sheet.preferredContentSize = size
                    container?.setNeedsLayout()
                    container?.layoutIfNeeded()
                }
            }
            applied = target
        }
    }
}

private extension UIView {
    /// The view controller presented as the sheet this view is in: the top of its view
    /// controllers (a child answers its ancestor's presenter too).
    var presentedController: UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if var controller = current as? UIViewController {
                while let parent = controller.parent { controller = parent }
                return controller.presentingViewController == nil ? nil : controller
            }
            responder = current.next
        }
        return nil
    }
}

/// The height a pairing step needs, its bar and safe area included, for the sheet to fit it.
private struct PairingSheetHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct PairingStage<Details: View, Actions: View>: View {
    let link: PairingLinkHeader.LinkState
    let title: LocalizedStringResource
    let message: LocalizedStringResource
    let focusTitle: Bool
    @AccessibilityFocusState private var titleFocused: Bool
    @ViewBuilder let details: Details
    @ViewBuilder let actions: Actions

    init(
        link: PairingLinkHeader.LinkState,
        title: LocalizedStringResource,
        message: LocalizedStringResource,
        focusTitle: Bool = false,
        @ViewBuilder details: () -> Details,
        @ViewBuilder actions: () -> Actions
    ) {
        self.link = link
        self.title = title
        self.message = message
        self.focusTitle = focusTitle
        self.details = details()
        self.actions = actions()
    }

    @State private var contentHeight: CGFloat = 0
    @State private var actionsHeight: CGFloat = 0
    @State private var bottomInset: CGFloat = 0
    @State private var topInset: CGFloat = 0

    var body: some View { scrolling }

    private var scrolling: some View {
        // Scrolls only when the step is taller than the sheet can grow (large text, landscape).
        ScrollView {
            contents.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        // With the keyboard up, keep the field and its feedback in view at large text sizes.
        .defaultScrollAnchor(link == .entering ? .bottom : nil, for: .initialOffset)
        .defaultScrollAnchor(link == .entering ? .bottom : nil, for: .sizeChanges)
        .scrollBounceBehavior(.basedOnSize)
        // iOS 27 defaults the edge under the toolbar to hard; soft reads better.
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        // The actions sit on the bottom safe area, as the system's own sheets: the space under
        // the last button is the safe area itself, with no margin of this app's.
        .safeAreaBar(edge: .bottom) {
            VStack { actions }
                .controlSize(.large)
                .padding(.horizontal)
                // Where the sheet has no bottom safe area (the iPad's centered form), the
                // standard margin keeps the last button off the edge. No width cap here or on
                // the contents: a cap narrower than the sheet adds to the side margin, which then
                // differs from the bottom one.
                .modifier(BottomMarginWithoutSafeArea(bottomInset: bottomInset))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionsHeight = $0 }
        }
        .background {
            Color.clear.onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
        // The bottom safe area is not counted: a height detent adds it on its own.
        // Nothing until the contents are measured: a height made of the bar alone would shrink the
        // sheet first and grow it after.
        .preference(
            key: PairingSheetHeight.self,
            value: contentHeight > 0 ? (topInset + contentHeight + actionsHeight).rounded(.up) : 0
        )
    }

    private var contents: some View {
        VStack(spacing: 24) {
            PairingLinkHeader(state: link)
            VStack(spacing: 8) {
                Text(title)
                    .font(.title.bold())
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                    .onAppear { if focusTitle { titleFocused = true } }
                Text(message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            details
        }
        .padding()
        .frame(maxWidth: .infinity)
    }
}

/// This device on one side, the Mac on the other, and between them where their link stands: the
/// same picture through every step of pairing, so only the middle changes.
struct PairingLinkHeader: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    enum LinkState: Hashable {
        /// A link from outside asks to pair; nothing was sent.
        case asking
        /// Talking to the Mac, or waiting for its owner.
        case waiting
        /// The person enters a code shown on the computer.
        case entering
        /// The person compares the link code on the two screens.
        case comparing
        case connected
        case failed
    }

    let state: LinkState

    var body: some View {
        HStack(spacing: 8) {
            Image(symbol: UIDevice.current.userInterfaceIdiom == .pad ? "trail.tablet" : "trail.iphone")
                .foregroundStyle(.tint)
            line
            Image(symbol: symbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(tint)
                .symbolEffect(.variableColor.iterative, isActive: state == .waiting && !reduceMotion)
                .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                .frame(width: 36)
            line
            Image(symbol: "trail.computer")
                .foregroundStyle(.tint)
        }
        .font(.system(size: 52))
        .symbolRenderingMode(.hierarchical)
        .animation(reduceMotion ? nil : .smooth, value: state)
        .accessibilityHidden(true)
    }

    private var line: some View {
        Capsule()
            .fill(state == .connected ? AnyShapeStyle(Color.green) : AnyShapeStyle(.quaternary))
            .frame(width: 28, height: 3)
    }

    private var symbol: String {
        switch state {
        case .asking: "trail.deep-links"
        case .waiting: "ellipsis"
        case .entering, .comparing: "trail.permissions"
        case .connected: "trail.success-fill"
        case .failed: "trail.warning-fill"
        }
    }

    private var tint: AnyShapeStyle {
        switch state {
        case .asking, .entering, .comparing: AnyShapeStyle(.tint)
        case .waiting: AnyShapeStyle(.secondary)
        case .connected: AnyShapeStyle(Color.green)
        case .failed: AnyShapeStyle(Color.orange)
        }
    }
}

/// What the Mac just paired brought to the list, by kind of device. Empty until its first list
/// arrives; a kind the Mac has none of is left out.
private struct PairedDevicesSummary: View {
    @Environment(MobileStore.self) private var store
    let hostID: RemoteHost.ID

    var body: some View {
        let devices = store.devices.filter { $0.id.hostID == hostID }
        let physical = devices.count { $0.isPhysical }
        let simulators = devices.count { !$0.isPhysical && !$0.isAndroid }
        let emulators = devices.count { !$0.isPhysical && $0.isAndroid }
        if !devices.isEmpty {
            VStack(spacing: 0) {
                row("pairing.paired.simulators", count: simulators)
                row("pairing.paired.emulators", count: emulators)
                row("pairing.paired.physical", count: physical)
            }
            .padding(.horizontal)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func row(_ title: LocalizedStringResource, count: Int) -> some View {
        if count > 0 {
            LabeledContent {
                Text(count, format: .number)
            } label: {
                Text(title)
            }
            .padding(.vertical, 12)
        }
    }
}

/// Local Network is off for the app, in a row of the Macs' list: where to turn it on (it is easy
/// to miss the alert and never see it again).
struct LocalNetworkNotice: View {
    @Environment(MobileStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(symbol: "trail.wifi-off")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .frame(width: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("local_network.denied.title")
                        .font(.headline)
                    Text("local_network.denied.message")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button("local_network.open_settings", symbol: "trail.settings") { store.openAppSettings() }
                .buttonStyle(.glassProminent)
                .controlSize(.regular)
                .padding(.leading, 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
