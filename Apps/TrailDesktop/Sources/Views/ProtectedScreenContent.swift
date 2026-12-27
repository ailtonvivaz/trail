import SwiftUI
import TrailMirror

/// What a screen hidden from captures (Android `FLAG_SECURE`) shows, written on the mirror's
/// black screen itself: nothing shows behind it, so glass would only add a layer. It lives inside
/// the display opening (`CanvasScreen`), so it turns with the device and stays in the frame.
/// Compact when the screen is wider than tall (smaller icon and type; the text stays, it is the
/// instruction). Touch and keys reach the device everywhere but on its controls.
///
/// A future Android foldable draws this per panel, like the 3D mirror draws each panel's
/// picture (`FoldMirrorCanvas`), so the notice folds with the screen in 3D; today it lives only in
/// the 2D mirror.
struct ProtectedScreenContent: View {
    @Bindable var workspace: DeviceWorkspaceController
    /// Inside a shell the notice paints the screen black. Without one it sits on the picture's
    /// own rectangle (the device's black frames) and paints nothing: Trail never draws a black
    /// block on the canvas (`DeviceScreenBackdrop`).
    var paintsScreen = true
    /// After the notice's Back or Cancel: the spinner holds until the device is read again.
    @State private var leaving = false

    private var presentation: ProtectedScreenPresentation? {
        // The mirror shows the device's protected screens itself (Android Emulator).
        guard !workspace.protectedScreen.isShownByMirror else { return nil }
        let applications = workspace.applications
        let hasSelectedApplication = applications.selectedApplicationID != nil
        return ProtectedScreenPresentation.resolve(
            screen: workspace.protectedScreen.screen,
            isEnrollingOnDevice: workspace.biometrics.isEnrollingOnDevice,
            // The glass overlay (`DeviceSurfaceNotice`) answers a prompt only while an app is
            // selected and the biometrics monitor sees it.
            biometricOverlayShowing: hasSelectedApplication && workspace.biometrics.prompt != nil,
            hasSelectedApplication: hasSelectedApplication,
            applicationName: { package in
                applications.inventory?.applications.first { $0.id == package }?.name
            }
        )
    }

    var body: some View {
        ZStack {
            if let presentation {
                // What the mirror really receives: black frames. Touch passes through it.
                if paintsScreen {
                    Color.black
                        .allowsHitTesting(false)
                }
                GeometryReader { proxy in
                    content(presentation, compact: proxy.size.width > proxy.size.height)
                        .padding(.horizontal, 20)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .environment(\.colorScheme, .dark)
                .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.25), value: presentation)
        .onChange(of: presentation) { _, _ in
            leaving = false
        }
    }

    @ViewBuilder
    private func content(_ presentation: ProtectedScreenPresentation, compact: Bool) -> some View {
        switch presentation {
        case .enrolling:
            notice(
                systemImage: nil,
                title: "protected.enrolling.title",
                detail: "protected.enrolling.detail",
                compact: compact
            ) {
                ProgressView().controlSize(.small)
            }
        case let .locked(credential):
            locked(credential, compact: compact)
        case let .biometricPrompt(needsApplication):
            notice(
                systemImage: "trail.fingerprint",
                title: "protected.biometric.title",
                detail: needsApplication ? "protected.biometric.select_app" : "protected.biometric.hidden",
                compact: compact
            ) {
                EmptyView()
            }
        case let .application(appName):
            notice(
                systemImage: "trail.protected-screen",
                title: "protected.app.title",
                detail: appName.map { name -> LocalizedStringResource in "protected.app.detail \(name)" }
                    ?? "protected.app.detail_unknown",
                compact: compact
            ) {
                Button(action: leave) {
                    if leaving {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("protected.leaving")
                        }
                    } else {
                        Label("protected.back", systemImage: "chevron.backward")
                    }
                }
                .disabled(leaving || !workspace.acceptsInput)
            }
        case let .confirmingCredential(credential):
            confirming(credential, compact: compact)
        }
    }

    /// Android asks for the device's credential outside the lock screen: the notice says so and
    /// offers Cancel (Back), borderless, as the biometric notice. The credential is typed on the
    /// keyboard, which reaches the device; the notice has no field.
    @ViewBuilder
    private func confirming(_ lock: DesktopLockCredential?, compact: Bool) -> some View {
        switch lock {
        case .pin, .password:
            notice(
                systemImage: "trail.secure-field",
                title: lock == .pin ? "protected.confirm.title_pin" : "protected.confirm.title_password",
                detail: lock == .pin ? "protected.confirm.pin_detail" : "protected.confirm.password_detail",
                compact: compact
            ) {
                cancelButton
            }
        case .pattern:
            notice(
                systemImage: "trail.secure-field",
                title: "protected.confirm.title_pattern",
                detail: "protected.confirm.pattern_detail",
                compact: compact
            ) {
                cancelButton
            }
        case nil:
            notice(
                systemImage: "trail.secure-field",
                title: "protected.confirm.title_unknown",
                detail: "protected.confirm.unknown_detail",
                compact: compact
            ) {
                cancelButton
            }
        }
    }

    private var cancelButton: some View {
        Button(action: leave) {
            if leaving {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("protected.cancelling")
                }
            } else {
                Text("protected.cancel")
            }
        }
        .buttonStyle(.borderless)
        .disabled(leaving || !workspace.acceptsInput)
    }

    /// Back (or Cancel) on the device, then the spinner until a read after it says the screen
    /// went (the notice changes with it), or until a few reads say it stayed (an app kept Back).
    /// Only the screen counts, not its keyboard: with the keyboard up the first Back closes it,
    /// and a read between the two keys shows the same screen without it.
    private func leave() {
        guard !leaving, workspace.leaveProtectedScreen() else { return }
        leaving = true
        let before = workspace.protectedScreen.screen.map { ScreenIdentity($0) }
        Task {
            for _ in 0..<Self.readsBeforeGivingUp {
                let read = await workspace.protectedScreen.nextRead()
                if read.map({ ScreenIdentity($0) }) != before { break }
            }
            leaving = false
        }
    }

    /// Pushed changes (or `nextRead` waits with none) the spinner waits for the screen to go after Back.
    private static let readsBeforeGivingUp = 3

    /// A protected screen apart from whether its keyboard is up.
    private struct ScreenIdentity: Equatable {
        let kind: DesktopProtectedScreen.Kind
        let packageName: String?

        init(_ screen: DesktopProtectedScreen) {
            kind = screen.kind
            packageName = screen.packageName
        }
    }

    @ViewBuilder
    private func locked(_ lock: DesktopLockCredential?, compact: Bool) -> some View {
        switch lock {
        case .pin, .password:
            notice(
                systemImage: "trail.device-locked",
                title: "protected.locked.title",
                detail: lock == .pin ? "protected.locked.pin_detail" : "protected.locked.password_detail",
                compact: compact
            ) {
                // No field and no button: the keyboard types into the device.
                EmptyView()
            }
        case .pattern:
            notice(
                systemImage: "trail.device-locked",
                title: "protected.locked.title",
                detail: "protected.locked.pattern_detail",
                compact: compact
            ) {
                EmptyView()
            }
        case nil:
            // Which credential is unknown: a field could take a pattern's place, so only say it.
            notice(
                systemImage: "trail.device-locked",
                title: "protected.locked.title",
                detail: "protected.locked.unknown_detail",
                compact: compact
            ) {
                EmptyView()
            }
        }
    }

    private func notice(
        systemImage: String?,
        title: LocalizedStringResource,
        detail: LocalizedStringResource,
        compact: Bool,
        @ViewBuilder actions: () -> some View
    ) -> some View {
        VStack(spacing: compact ? 6 : 10) {
            Group {
                if let systemImage {
                    Image(symbol: systemImage)
                        .font(.system(size: compact ? 24 : 34))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(title).font(.headline)
                Text(detail)
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The text is not a control: touch under it reaches the device.
            .allowsHitTesting(false)
            actions().padding(.top, compact ? 0 : 4)
        }
        .frame(maxWidth: 260)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .contain)
    }
}
