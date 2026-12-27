//! What the screen reader steps need of the device, as traits so they are tested without one, and
//! their production implementations over the Session's connection.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{EventStream, TrailError};
use trail_ios_device_accessibility::{
    IosDeviceVoiceOverObservation, IosDeviceVoiceOverSpeech, IosDeviceVoiceOverSpeechFailure,
};
use trail_ios_device_contracts::{
    IosDeviceConfigurationActions, IosDeviceConnectionInputFailure, IosDeviceInputFailure, IosDeviceServiceFailure,
    IosDeviceStateToolsConnection, IosDeviceTouchContact,
};
use trail_ios_device_diagnostics::IosDeviceCallError;
use trail_ios_shared::{VoiceOverAnnouncement, VoiceOverCursor, VoiceOverSpeechReading};

/// What sending an input to VoiceOver fails with: the input link's own failure is told apart from a
/// failed service read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum IosDeviceScreenReaderError {
    Input(IosDeviceInputFailure),
    Call(IosDeviceCallError),
}

impl std::fmt::Display for IosDeviceScreenReaderError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Input(failure) => f.write_str(failure.message()),
            Self::Call(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for IosDeviceScreenReaderError {}

impl From<IosDeviceInputFailure> for IosDeviceScreenReaderError {
    fn from(failure: IosDeviceInputFailure) -> Self {
        Self::Input(failure)
    }
}

impl From<IosDeviceCallError> for IosDeviceScreenReaderError {
    fn from(error: IosDeviceCallError) -> Self {
        Self::Call(error)
    }
}

impl From<IosDeviceServiceFailure> for IosDeviceScreenReaderError {
    fn from(failure: IosDeviceServiceFailure) -> Self {
        Self::Call(failure.into())
    }
}

impl From<TrailError> for IosDeviceScreenReaderError {
    fn from(error: TrailError) -> Self {
        Self::Call(error.into())
    }
}

impl From<IosDeviceConnectionInputFailure> for IosDeviceScreenReaderError {
    fn from(failure: IosDeviceConnectionInputFailure) -> Self {
        match failure {
            IosDeviceConnectionInputFailure::Input(failure) => failure.into(),
            IosDeviceConnectionInputFailure::Trail(error) => error.into(),
        }
    }
}

/// The two things the provider needs of VoiceOver's switch.
#[async_trait]
pub(crate) trait IosDeviceVoiceOverControlling: Send + Sync {
    async fn is_enabled(&self) -> Result<bool, IosDeviceCallError>;
    async fn set_enabled(&self, enabled: bool) -> Result<(), IosDeviceCallError>;
}

/// VoiceOver through the device's configuration actions, over the connection's device services.
pub(crate) struct IosDeviceVoiceOverActions {
    pub connection: Arc<dyn IosDeviceStateToolsConnection>,
}

#[async_trait]
impl IosDeviceVoiceOverControlling for IosDeviceVoiceOverActions {
    /// An explicit read of the device (a `state` request, the check before a command, the
    /// confirmation after a switch); it also feeds the observation, so what the observation holds
    /// never lags what Trail just saw.
    async fn is_enabled(&self) -> Result<bool, IosDeviceCallError> {
        let observation = IosDeviceVoiceOverObservation::attached(self.connection.as_ref());
        // The channel first: a toggle after this read is then pushed, never missed.
        observation.watch().await;
        let services = self.connection.device_services()?;
        let enabled = IosDeviceConfigurationActions::voice_over_enabled(&services).await?;
        observation.record(enabled);
        Ok(enabled)
    }

    async fn set_enabled(&self, enabled: bool) -> Result<(), IosDeviceCallError> {
        let services = self.connection.device_services()?;
        if !enabled && let Some(speech) = self.connection.attachments().existing::<IosDeviceVoiceOverSpeech>() {
            speech.release_before_off().await;
        }
        IosDeviceConfigurationActions::set_voice_over(enabled, &services).await?;
        IosDeviceVoiceOverObservation::attached(self.connection.as_ref()).record(enabled);
        Ok(())
    }
}

/// Sends one VoiceOver key chord.
#[async_trait]
pub(crate) trait IosDeviceKeyChordSending: Send + Sync {
    async fn send_key_chord(&self, usages: &[u16]) -> Result<(), IosDeviceScreenReaderError>;
}

/// Sends one multi-touch HID frame.
#[async_trait]
pub(crate) trait IosDeviceMultiTouchSending: Send + Sync {
    async fn send_touch_contacts(&self, contacts: &[IosDeviceTouchContact]) -> Result<(), IosDeviceScreenReaderError>;
}

/// Both senders over the Session's connection.
pub(crate) struct IosDeviceConnectionInput {
    pub connection: Arc<dyn IosDeviceStateToolsConnection>,
}

#[async_trait]
impl IosDeviceKeyChordSending for IosDeviceConnectionInput {
    async fn send_key_chord(&self, usages: &[u16]) -> Result<(), IosDeviceScreenReaderError> {
        Ok(self.connection.send_key_chord(usages).await?)
    }
}

#[async_trait]
impl IosDeviceMultiTouchSending for IosDeviceConnectionInput {
    async fn send_touch_contacts(&self, contacts: &[IosDeviceTouchContact]) -> Result<(), IosDeviceScreenReaderError> {
        Ok(self.connection.send_touch_contacts(contacts).await?)
    }
}

/// The reader of VoiceOver's speech, app announcements and cursor.
#[async_trait]
pub(crate) trait IosDeviceVoiceOverSpeechReading: VoiceOverSpeechReading {
    async fn start(&self) -> Result<(), IosDeviceVoiceOverSpeechFailure>;
    fn announcements(&self, mark: Option<u64>) -> (Vec<VoiceOverAnnouncement>, u64);
    fn cursor(&self) -> Option<VoiceOverCursor>;
    fn changes(&self) -> EventStream<()>;
}

#[async_trait]
impl IosDeviceVoiceOverSpeechReading for IosDeviceVoiceOverSpeech {
    async fn start(&self) -> Result<(), IosDeviceVoiceOverSpeechFailure> {
        IosDeviceVoiceOverSpeech::start(self).await
    }

    fn announcements(&self, mark: Option<u64>) -> (Vec<VoiceOverAnnouncement>, u64) {
        IosDeviceVoiceOverSpeech::announcements(self, mark)
    }

    fn cursor(&self) -> Option<VoiceOverCursor> {
        IosDeviceVoiceOverSpeech::cursor(self)
    }

    fn changes(&self) -> EventStream<()> {
        IosDeviceVoiceOverSpeech::changes(self)
    }
}
