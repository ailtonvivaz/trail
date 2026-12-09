import Foundation

/// The Android screen lock's credential, as `dumpsys lock_settings` names it.
enum DesktopLockCredential: String, Hashable, Sendable {
    case pin
    case password
    case pattern
}

/// A screen the guest keeps out of every capture (Android `FLAG_SECURE`): the mirror receives
/// black frames while it shows. Read from the daemon.
struct DesktopProtectedScreen: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// The keyguard bouncer asking for the screen lock's credential; nil when the daemon
        /// cannot tell which.
        case lockScreen(DesktopLockCredential?)
        /// Android asking for the device's credential outside the lock screen (Settings, an app
        /// confirming the user); nil when the daemon cannot tell which.
        case credentialConfirmation(DesktopLockCredential?)
        /// An app's BiometricPrompt.
        case biometricPrompt
        /// Any other secure window, usually an app's own screen (banking, passwords).
        case application
    }

    let kind: Kind
    /// The package that owns the secure window, when the daemon knows it.
    let packageName: String?
    /// The on-screen keyboard is up over it, as hidden as the screen: Back closes it first.
    var keyboardShown = false

}

/// What the mirror's screen says over the black frames of a protected screen. Pure, so the
/// precedence is tested without a view.
enum ProtectedScreenPresentation: Hashable, Sendable {
    /// Trail walks the device's Settings to enroll a fingerprint; they mirror black.
    case enrolling
    /// The bouncer: a PIN or password can be typed from the notice, a pattern only drawn; an
    /// unknown credential only says to unlock on the mirror.
    case locked(DesktopLockCredential?)
    /// Android asks for the device's credential to go on: typed from the notice like the lock
    /// screen's, or cancelled (Back).
    case confirmingCredential(DesktopLockCredential?)
    /// An app asks for biometrics while the glass overlay that answers it is not showing.
    /// `needsApplication`: no app is selected, which the overlay needs.
    case biometricPrompt(needsApplication: Bool)
    /// Any other secure window; `appName` is the app's name, its package, or nil when unknown.
    case application(appName: String?)

    /// `applicationName` resolves a package to the name the inventory gives it.
    static func resolve(
        screen: DesktopProtectedScreen?,
        isEnrollingOnDevice: Bool,
        biometricOverlayShowing: Bool,
        hasSelectedApplication: Bool,
        applicationName: (String) -> String?
    ) -> ProtectedScreenPresentation? {
        // Enrolling covers whatever Settings shows meanwhile, before the daemon reads it.
        if isEnrollingOnDevice { return .enrolling }
        guard let screen else { return nil }
        switch screen.kind {
        case let .lockScreen(credential):
            return .locked(credential)
        case let .credentialConfirmation(credential):
            return .confirmingCredential(credential)
        case .biometricPrompt:
            // The prompt is answered on glass (`DeviceSurfaceNotice`); the screen says it only
            // when that overlay is not there.
            guard !biometricOverlayShowing else { return nil }
            return .biometricPrompt(needsApplication: !hasSelectedApplication)
        case .application:
            let name = screen.packageName.map { applicationName($0) ?? $0 }
            return .application(appName: name)
        }
    }
}
