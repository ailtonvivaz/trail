/// A screen the guest keeps out of every capture (Android `FLAG_SECURE`).
///
/// The screen stream and screenshots show such a screen as black; input still reaches it. Trail
/// reports what is there so its user (or an agent) knows why the mirror is black and what the
/// screen asks for. Trail never unlocks a device nor bypasses the protection.
public struct ProtectedScreen: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, Hashable, CaseIterable {
        /// The lock screen's credential entry (the bouncer): PIN, password or pattern.
        case lockScreen
        /// Android asking for the device's credential to go on, outside the lock screen: Settings
        /// before a security change, or an app confirming the user (`ConfirmLock*`,
        /// `ConfirmDeviceCredential*`).
        case credentialConfirmation
        /// The system biometric prompt (fingerprint sheet) an app raised.
        case biometricPrompt
        /// Any other window the app marked secure (banking screens, Settings' enrollment).
        case application

        /// The screen asks for the device's credential (it carries `credential`, no package).
        public var asksForCredential: Bool { self == .lockScreen || self == .credentialConfirmation }
    }

    public enum Credential: String, Codable, Sendable, Hashable, CaseIterable {
        case pin
        case password
        case pattern
        /// The keyguard is up but the device is not locked (swipe up to continue, nothing is
        /// asked): the normal state of Android after a fold or a screen-off. It is NOT
        /// `FLAG_SECURE`: the capture shows it.
        case swipe
    }

    public let kind: Kind
    /// The credential asked for; `lockScreen` and `credentialConfirmation` only, nil when unknown.
    public let credential: Credential?
    /// `application`: the secure window's package (e.g. `com.android.settings`).
    /// `biometricPrompt`: the app that raised the prompt, when known.
    public let packageName: String?

    /// The on-screen keyboard is up over the screen. It is as hidden as the screen, and Back
    /// closes it first, so leaving takes a second Back.
    public let keyboardShown: Bool

    /// The keyguard is up over a device that is not locked (swipe up continues). Unlike every other
    /// protected screen the capture shows it (it is not `FLAG_SECURE`), and nothing is typed to
    /// leave it: Trail still never unlocks the device by itself.
    public var isSwipeLock: Bool { kind == .lockScreen && credential == .swipe }

    public init(
        kind: Kind,
        credential: Credential? = nil,
        packageName: String? = nil,
        keyboardShown: Bool = false
    ) {
        self.kind = kind
        self.credential = kind.asksForCredential ? credential : nil
        self.packageName = kind.asksForCredential ? nil : packageName
        self.keyboardShown = keyboardShown
    }
}

/// The protected screen a Session read; `protectedScreen` nil means nothing is protected and the
/// capture shows what is there.
public struct ProtectedScreenObservation: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let protectedScreen: ProtectedScreen?
    /// This device's screen stream and screenshots show its protected screens anyway (the Android
    /// Emulator's own host composition): the screen is still reported (the device asks for its
    /// credential, an agent must know it is locked) but nothing has to stand in for it on the
    /// mirror. False where the capture is black on them (an Android device over ADB).
    public let captureShowsProtectedScreens: Bool

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        protectedScreen: ProtectedScreen?,
        captureShowsProtectedScreens: Bool
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.protectedScreen = protectedScreen
        self.captureShowsProtectedScreens = captureShowsProtectedScreens
    }
}

/// Platform capability of a Session whose guest can keep a screen out of capture. Read on the
/// host, without the Runner, so it answers while the device is locked too. A platform whose
/// capture always shows everything (iOS Simulator) does not implement it.
public protocol ProtectedScreenConnection: DeviceSessionConnection {
    /// The top-most protected screen now showing, or nil when nothing is protected.
    func protectedScreen() async throws -> ProtectedScreen?

    /// The Session's capture (stream and screenshots) shows protected screens anyway.
    var captureShowsProtectedScreens: Bool { get }
}
