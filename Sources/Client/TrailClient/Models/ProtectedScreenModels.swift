/// A screen the guest keeps out of every capture (Android `FLAG_SECURE`): the screen stream and
/// screenshots show it black while input still reaches it. `lockScreen` is the lock screen's
/// credential entry (`credential` says which, nil when unknown); `credentialConfirmation` Android
/// asking for the device's credential outside it (Settings, an app confirming the user); `biometricPrompt` the system
/// fingerprint sheet (`packageName` the app that raised it, when known); `application` any other
/// window an app marked secure (`packageName` its package). Trail never unlocks a device.
public struct ProtectedScreen: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case lockScreen
        case credentialConfirmation
        case biometricPrompt
        case application

        /// The screen asks for the device's credential (it carries `credential`, no package).
        public var asksForCredential: Bool { self == .lockScreen || self == .credentialConfirmation }
    }

    public enum Credential: String, Codable, Hashable, Sendable, CaseIterable {
        case pin
        case password
        case pattern
        /// Keyguard up, device not locked (swipe up continues); the capture shows it.
        case swipe
    }

    public let kind: Kind
    public let credential: Credential?
    public let packageName: String?
    /// The on-screen keyboard is up over the screen: hidden too, and the first Back only closes it.
    public let keyboardShown: Bool

    /// Lock screen without a credential (swipe up): shown by the capture, not hidden.
    public var isSwipeLock: Bool { kind == .lockScreen && credential == .swipe }

    public init(
        kind: Kind,
        credential: Credential? = nil,
        packageName: String? = nil,
        keyboardShown: Bool = false
    ) {
        self.kind = kind
        self.credential = credential
        self.packageName = packageName
        self.keyboardShown = keyboardShown
    }
}

/// A protected-screen read: `protectedScreen` nil means nothing is protected (the capture shows
/// what is there), and is always nil on iOS Simulator. `captureShowsProtectedScreens`: this
/// device's stream and screenshots show protected screens anyway (Android Emulator), so nothing
/// stands in for them on the mirror; the screen is still reported because it asks for the
/// device's credential.
public struct ProtectedScreenResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let protectedScreen: ProtectedScreen?
    public let captureShowsProtectedScreens: Bool
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        protectedScreen: ProtectedScreen?,
        captureShowsProtectedScreens: Bool = false,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.protectedScreen = protectedScreen
        self.captureShowsProtectedScreens = captureShowsProtectedScreens
        self.metadata = metadata
    }
}
