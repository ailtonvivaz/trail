//! A screen the guest keeps out of every capture (Android `FLAG_SECURE`).
//!
//! The screen stream and screenshots show such a screen as black; input still reaches it. Trail
//! reports what is there so its user (or an agent) knows why the mirror is black and what the screen
//! asks for. Trail never unlocks a device nor bypasses the protection.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailResult};
use trail_runtime::DeviceSessionConnection;

string_enum! {
    pub enum ProtectedScreenKind {
        /// The lock screen's credential entry (the bouncer): PIN, password or pattern.
        LockScreen = "lockScreen",
        /// Android asking for the device's credential to go on, outside the lock screen: Settings
        /// before a security change, or an app confirming the user (`ConfirmLock*`,
        /// `ConfirmDeviceCredential*`).
        CredentialConfirmation = "credentialConfirmation",
        /// The system biometric prompt (fingerprint sheet) an app raised.
        BiometricPrompt = "biometricPrompt",
        /// Any other window the app marked secure (banking screens, Settings' enrollment).
        Application = "application",
    }
}

impl ProtectedScreenKind {
    /// The screen asks for the device's credential (it carries `credential`, no package).
    pub fn asks_for_credential(self) -> bool {
        matches!(self, Self::LockScreen | Self::CredentialConfirmation)
    }
}

string_enum! {
    pub enum ProtectedScreenCredential {
        Pin = "pin",
        Password = "password",
        Pattern = "pattern",
        /// The keyguard is up but the device is not locked (swipe up to continue, nothing is asked):
        /// the normal state of Android after a fold or a screen-off. It is NOT `FLAG_SECURE`: the
        /// capture shows it.
        Swipe = "swipe",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct ProtectedScreen {
    pub kind: ProtectedScreenKind,
    /// The credential asked for; `lockScreen` and `credentialConfirmation` only, `None` when unknown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub credential: Option<ProtectedScreenCredential>,
    /// `application`: the secure window's package (e.g. `com.android.settings`). `biometricPrompt`:
    /// the app that raised the prompt, when known.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_name: Option<String>,
    /// The on-screen keyboard is up over the screen. It is as hidden as the screen, and Back closes
    /// it first, so leaving takes a second Back.
    pub keyboard_shown: bool,
}

impl ProtectedScreen {
    pub fn new(
        kind: ProtectedScreenKind,
        credential: Option<ProtectedScreenCredential>,
        package_name: Option<String>,
        keyboard_shown: bool,
    ) -> Self {
        let asks = kind.asks_for_credential();
        Self {
            kind,
            credential: credential.filter(|_| asks),
            package_name: package_name.filter(|_| !asks),
            keyboard_shown,
        }
    }

    /// The keyguard is up over a device that is not locked (swipe up continues). Unlike every other
    /// protected screen the capture shows it (it is not `FLAG_SECURE`), and nothing is typed to leave
    /// it: Trail still never unlocks the device by itself.
    pub fn is_swipe_lock(&self) -> bool {
        self.kind == ProtectedScreenKind::LockScreen
            && self.credential == Some(ProtectedScreenCredential::Swipe)
    }
}

/// The protected screen a Session read; `protected_screen` `None` means nothing is protected and the
/// capture shows what is there.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProtectedScreenObservation {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub protected_screen: Option<ProtectedScreen>,
    /// This device's screen stream and screenshots show its protected screens anyway (the Android
    /// Emulator's own host composition): the screen is still reported (the device asks for its
    /// credential, an agent must know it is locked) but nothing has to stand in for it on the mirror.
    /// False where the capture is black on them (an Android device over ADB).
    pub capture_shows_protected_screens: bool,
}

/// Platform capability of a Session whose guest can keep a screen out of capture. Read on the host,
/// without the Runner, so it answers while the device is locked too. A platform whose capture always
/// shows everything (iOS Simulator) does not implement it.
#[async_trait]
pub trait ProtectedScreenConnection: DeviceSessionConnection {
    /// The top-most protected screen now showing, or `None` when nothing is protected.
    async fn protected_screen(&self) -> TrailResult<Option<ProtectedScreen>>;

    /// The Session's capture (stream and screenshots) shows protected screens anyway.
    fn capture_shows_protected_screens(&self) -> bool;
}
