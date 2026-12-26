//! The VoiceOver surface of a Simulator Session.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_ios_guest::IosSimulatorVoiceOver;
use trail_runtime::{DeviceSessionConnection, NormalizedPoint};

#[async_trait]
pub trait IosScreenReaderConnection: DeviceSessionConnection {
    /// The Session's VoiceOver.
    async fn voice_over_controller(&self) -> TrailResult<Arc<IosSimulatorVoiceOver>>;

    /// Turns VoiceOver on or off and returns the state read back.
    async fn set_voice_over_enabled(&self, enabled: bool) -> TrailResult<bool>;

    /// A finger on `point` while VoiceOver is on.
    async fn voice_over_tap(&self, point: NormalizedPoint) -> TrailResult<()>;
}
