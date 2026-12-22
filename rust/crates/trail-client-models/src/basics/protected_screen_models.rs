//! Screens the guest keeps out of every capture.

use serde::{Deserialize, Serialize};

use super::ResponseMetadata;

crate::wire_enum! {
    ProtectedScreenKind {
        LockScreen => "lockScreen",
        CredentialConfirmation => "credentialConfirmation",
        BiometricPrompt => "biometricPrompt",
        Application => "application",
    }
}

impl ProtectedScreenKind {
    /// The screen asks for the device's credential (it carries `credential`, no package).
    pub fn asks_for_credential(self) -> bool {
        matches!(self, Self::LockScreen | Self::CredentialConfirmation)
    }
}

crate::wire_enum! {
    ProtectedScreenCredential {
        Pin => "pin",
        Password => "password",
        Pattern => "pattern",
        // Keyguard up, device not locked (swipe up continues); the capture shows it.
        Swipe => "swipe",
    }
}

/// A screen the guest keeps out of every capture (Android `FLAG_SECURE`): the screen stream and
/// screenshots show it black while input still reaches it. `lockScreen` is the lock screen's
/// credential entry (`credential` says which, absent when unknown); `credentialConfirmation` Android
/// asking for the device's credential outside it (Settings, an app confirming the user);
/// `biometricPrompt` the system fingerprint sheet (`package_name` the app that raised it, when
/// known); `application` any other window an app marked secure (`package_name` its package). Trail
/// never unlocks a device.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProtectedScreen {
    pub kind: ProtectedScreenKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub credential: Option<ProtectedScreenCredential>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_name: Option<String>,
    /// The on-screen keyboard is up over the screen: hidden too, and the first Back only closes it.
    pub keyboard_shown: bool,
}

impl ProtectedScreen {
    /// Lock screen without a credential (swipe up): shown by the capture, not hidden.
    pub fn is_swipe_lock(&self) -> bool {
        self.kind == ProtectedScreenKind::LockScreen
            && self.credential == Some(ProtectedScreenCredential::Swipe)
    }
}

/// A protected-screen read: `protected_screen` absent means nothing is protected (the capture shows
/// what is there), and is always absent on iOS Simulator. `capture_shows_protected_screens`: this
/// device's stream and screenshots show protected screens anyway (Android Emulator), so nothing
/// stands in for them on the mirror; the screen is still reported because it asks for the device's
/// credential.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ProtectedScreenResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "protectedScreen", skip_serializing_if = "Option::is_none")]
    pub protected_screen: Option<ProtectedScreen>,
    #[serde(rename = "captureShowsProtectedScreens")]
    pub capture_shows_protected_screens: bool,
    pub metadata: ResponseMetadata,
}
