//! The Session connection of a physical iPhone as the device-state tool providers see it.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::TrailError;
use trail_runtime::ScreenRect;

use crate::{
    IosDeviceClipboardServices, IosDeviceConfigurationServices, IosDeviceGenerationAttachments, IosDeviceInputFailure,
    IosDeviceLocationServices, IosDeviceLogServices, IosDevicePerformanceServices, IosDeviceRegionalServices,
    IosDeviceServiceFailure, IosDeviceServices, IosDeviceTouchContact,
};

/// Why a VoiceOver input sent through the connection failed: the device's own input failure, which
/// the caller maps by operation, or an error the connection already told (a refused or closed
/// Session).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosDeviceConnectionInputFailure {
    Input(IosDeviceInputFailure),
    Trail(TrailError),
}

impl From<IosDeviceInputFailure> for IosDeviceConnectionInputFailure {
    fn from(failure: IosDeviceInputFailure) -> Self {
        Self::Input(failure)
    }
}

impl From<TrailError> for IosDeviceConnectionInputFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

impl std::fmt::Display for IosDeviceConnectionInputFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Input(failure) => failure.fmt(f),
            Self::Trail(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for IosDeviceConnectionInputFailure {}

/// The state tools of the connection's generation. Narrow on purpose: providers borrow it and never
/// keep it.
#[async_trait]
pub trait IosDeviceStateToolsConnection: Send + Sync {
    /// The apps and processes (to resolve an application to its pid).
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure>;

    fn location_services(&self) -> Result<Arc<dyn IosDeviceLocationServices>, IosDeviceServiceFailure>;

    fn clipboard_services(&self) -> Result<Arc<dyn IosDeviceClipboardServices>, IosDeviceServiceFailure>;

    fn configuration_services(&self) -> Result<Arc<dyn IosDeviceConfigurationServices>, IosDeviceServiceFailure>;

    fn performance_services(&self) -> Result<Arc<dyn IosDevicePerformanceServices>, IosDeviceServiceFailure>;

    fn regional_services(&self) -> Result<Arc<dyn IosDeviceRegionalServices>, IosDeviceServiceFailure> {
        Err(IosDeviceServiceFailure::Unsupported("This physical device connection has no regional settings.".into()))
    }

    /// The device's logs (the VoiceOver speech reader opens the `vot` process's stream).
    fn log_services(&self) -> Result<Arc<dyn IosDeviceLogServices>, IosDeviceServiceFailure> {
        Err(IosDeviceServiceFailure::Unsupported("This physical device connection has no log services.".into()))
    }

    /// Sends one frame of a VoiceOver gesture (1...5 contacts, in the screen geometry's space): one
    /// contact as the plain touch, two or more as the multi-touch report.
    async fn send_touch_contacts(
        &self,
        contacts: &[IosDeviceTouchContact],
    ) -> Result<(), IosDeviceConnectionInputFailure> {
        let _ = contacts;
        Err(IosDeviceInputFailure::Unavailable("Multi-touch is not available on this connection.".into()).into())
    }

    /// Sends one VoiceOver keyboard chord (HID keyboard page usages, modifiers first) through the
    /// Universal Control keyboard: pressed in order, released in reverse.
    async fn send_key_chord(&self, usages: &[u16]) -> Result<(), IosDeviceConnectionInputFailure> {
        let _ = usages;
        Err(IosDeviceInputFailure::Unavailable("Keyboard chords are not available on this connection.".into()).into())
    }

    /// Whether VoiceOver reads touches that come from the host (iOS 27 and later). On iOS 26 they go
    /// to the app under VoiceOver, so a point cannot be focused from the host.
    fn voice_over_reads_host_touch(&self) -> bool {
        true
    }

    /// The screen's viewport in points, the way the interface is turned now (landscape when the UI
    /// draws sideways), without reading the accessibility tree: the interface's grid the last tree
    /// read found while the device is held the same way (iPad Display Zoom), else lockdown's size
    /// (cached by the generation) and the cached orientation. `None` when it cannot be read (logged by
    /// the connection); never fails, so a receipt never fails for it.
    async fn screen_viewport_in_points(&self) -> Option<ScreenRect> {
        None
    }

    /// The RSD services the device lists (which tools it can serve at all: a missing instruments hub
    /// is a missing developer disk image).
    fn offered_services(&self) -> Vec<String>;

    /// What tool providers keep for this generation (such as the cached configuration snapshot). A
    /// connection without storage gets a fresh one per call: nothing is shared, so nothing is wrongly
    /// kept.
    fn attachments(&self) -> Arc<IosDeviceGenerationAttachments> {
        Arc::new(IosDeviceGenerationAttachments::new())
    }

    /// The device's UDID, for logs.
    fn udid(&self) -> String {
        "unknown".into()
    }
}
