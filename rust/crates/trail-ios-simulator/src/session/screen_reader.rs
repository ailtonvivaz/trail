//! The Session's VoiceOver.

use std::sync::Arc;
use std::sync::atomic::Ordering;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_guest::{IosSimulatorVoiceOver, IosVoiceOverRestoreMoment};
use trail_ios_simulator_tools::IosScreenReaderConnection;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{
    NormalizedPoint, PhysicalInputAction, PlatformInputAction, PlatformInputActionRequest,
    RuntimeShutdownPreparingConnection, ScreenReaderKind, ScreenReaderState, ScreenReaderStateConnection,
};

use super::IosSimulatorSessionConnection;

impl IosSimulatorSessionConnection {
    pub(super) fn voice_over_is_on(&self) -> bool {
        self.voice_over.as_ref().is_some_and(|voice_over| voice_over.observed_enabled())
    }

    /// Older runtimes can speak and move the VoiceOver cursor, but screen contacts can reach the
    /// foreground app while VoiceOver is enabled. Read the setting in the guest before dispatch:
    /// the host's preference can lag a change made outside Trail.
    pub(super) async fn require_voice_over_touch_available(&self) -> TrailResult<()> {
        if self.supports_voice_over_touch {
            return Ok(());
        }
        let enabled = match (&self.read_voice_over_for_touch, &self.voice_over) {
            (Some(read), _) => read().await?,
            (None, Some(voice_over)) => voice_over.enabled_for_touch().await?,
            (None, None) => false,
        };
        if !enabled {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::InputUnsupported,
            format!(
                "Touch gestures with VoiceOver require an iOS {} or later simulator.",
                Self::MINIMUM_VOICE_OVER_TOUCH_MAJOR_VERSION
            ),
        )
        .detail("reason", "ios_simulator_voiceover_touch_unsupported"))
    }

    /// Puts VoiceOver back off when a daemon that died had turned it on. Before the first lease, so
    /// nothing reads the old state.
    pub(crate) async fn restore_voice_over_left_by_dead_daemon(&self) {
        if let Some(voice_over) = &self.voice_over {
            voice_over.restore(IosVoiceOverRestoreMoment::Acquisition).await;
        }
    }

    /// A Session that found VoiceOver on (a daemon restart, a Session after idleness, VoiceOver
    /// turned on outside Trail) opened its HID connection after VoiceOver started, and VoiceOver
    /// drops touches from it. Before the first touch: the connection, then VoiceOver off and on
    /// again. The reader ends as it was; only its speech says it restarted.
    pub(super) async fn rebind_voice_over_to_touch_if_needed(&self) -> TrailResult<()> {
        let Some(voice_over) = &self.voice_over else { return Ok(()) };
        if !self.voice_over_predates_touch.swap(false, Ordering::AcqRel) || !voice_over.observed_enabled() {
            return Ok(());
        }
        self.prepare_interactive_input().await?;
        LOG.debug(
            "VoiceOver predates this Session's HID connection; restarting it before the first touch",
            &[("device", LogValue::id(&self.device_id))],
        );
        voice_over.restart_for_new_touch_connection().await
    }
}

#[async_trait]
impl ScreenReaderStateConnection for IosSimulatorSessionConnection {
    async fn screen_reader_state(&self) -> TrailResult<Option<ScreenReaderState>> {
        let Some(voice_over) = &self.voice_over else { return Ok(None) };
        Ok(Some(ScreenReaderState::new(voice_over.observed_enabled(), ScreenReaderKind::VoiceOver)))
    }
}

#[async_trait]
impl RuntimeShutdownPreparingConnection for IosSimulatorSessionConnection {
    async fn prepare_for_runtime_shutdown(&self) {
        if let Some(voice_over) = &self.voice_over {
            voice_over.restore(IosVoiceOverRestoreMoment::RuntimeShutdown).await;
        }
    }
}

#[async_trait]
impl IosScreenReaderConnection for IosSimulatorSessionConnection {
    async fn voice_over_controller(&self) -> TrailResult<Arc<IosSimulatorVoiceOver>> {
        self.require_available()?;
        self.voice_over.clone().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Trail has no VoiceOver helper wired for the iOS Simulator.",
            )
            .detail("capability", "screenReader")
        })
    }

    async fn set_voice_over_enabled(&self, enabled: bool) -> TrailResult<bool> {
        let voice_over = self.voice_over_controller().await?;
        if enabled && self.supports_voice_over_touch {
            self.prepare_interactive_input().await?;
        }
        let state = voice_over.set_enabled(enabled).await?;
        // Started (or stopped) after this Session's HID connection: nothing to restart.
        self.voice_over_predates_touch.store(false, Ordering::Release);
        Ok(state)
    }

    async fn voice_over_tap(&self, point: NormalizedPoint) -> TrailResult<()> {
        let request = PlatformInputActionRequest {
            action_id: format!("screen-reader-cursor-{}", uuid::Uuid::new_v4()),
            action: PlatformInputAction::Physical(PhysicalInputAction::Tap { point }),
            grounding: None,
            scrolls_past_screen_reader: false,
            deadline: None,
        };
        self.perform_input_request(request).await.map(|_| ())
    }
}
