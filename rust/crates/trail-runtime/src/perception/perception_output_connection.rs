//! What a Session connection offers to read the UI tree.

use async_trait::async_trait;
use trail_base::TrailResult;

use super::{PerceptionRequest, PlatformPerceptionObservation};
use crate::session::DeviceSessionConnection;

#[async_trait]
pub trait PerceptionOutputConnection: DeviceSessionConnection {
    /// Which tree a capture reads. A `ForegroundSurface` capture reads whatever app is in front, so
    /// the Runtime checks the application context before trusting it as `application_id`'s.
    fn perception_scope(&self) -> PerceptionScope {
        PerceptionScope::Application
    }

    async fn capture_perception(
        &self,
        request: &PerceptionRequest,
    ) -> TrailResult<PlatformPerceptionObservation>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PerceptionScope {
    /// The capture reads the requested application's own tree and fails if it is not in front.
    Application,
    /// The capture reads the frontmost application's tree (iOS host accessibility tree).
    ForegroundSurface,
}
