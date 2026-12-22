//! The screen stream operations of the client.

use std::sync::Arc;

use trail_base::{ContinuousRuntimeClock, SharedClock};

use super::{ScreenStream, ScreenStreamProtocol, ScreenStreamSocketFactory, SystemScreenStreamSocketFactory};
use crate::{TrailClient, TrailClientError, TrailClientErrorCode, TrailClientResult};

impl TrailClient {
    /// Opens one connection-scoped screen stream and keeps its Runtime Session leased until close.
    pub async fn open_screen_stream(&self, device_id: &str) -> TrailClientResult<ScreenStream> {
        self.screen_stream(device_id, false).await
    }

    /// Watches `device_id` read-only through this daemon: the screen of the Session held on this
    /// Mac (by this daemon, or relayed from another Trail on this Mac that holds the device). The
    /// stream holds no lease (no presence, no agent control), takes no input and ends when that
    /// Session retires; until one exists, opening waits.
    pub async fn watch_screen_stream(&self, device_id: &str) -> TrailClientResult<ScreenStream> {
        self.screen_stream(device_id, true).await
    }

    async fn screen_stream(&self, device_id: &str, watch: bool) -> TrailClientResult<ScreenStream> {
        validate_stream_identity(device_id, &self.client_instance_id)?;
        let factory: Arc<dyn ScreenStreamSocketFactory> = Arc::new(SystemScreenStreamSocketFactory);
        let clock: SharedClock = ContinuousRuntimeClock::shared();
        self.with_ensured_endpoint(|endpoint| {
            ScreenStreamProtocol::open(
                endpoint,
                device_id.to_owned(),
                self.client_kind,
                self.client_instance_id.clone(),
                watch,
                factory.clone(),
                clock.clone(),
            )
        })
        .await
    }
}

fn validate_stream_identity(device_id: &str, client_instance_id: &str) -> TrailClientResult<()> {
    let empty = |message: &str, field: &str| {
        TrailClientError::new(TrailClientErrorCode::InvalidArgument, message).detail("field", field)
    };
    if device_id.is_empty() {
        return Err(empty("The device ID must not be empty.", "deviceId"));
    }
    if client_instance_id.is_empty() {
        return Err(empty("The client instance ID must not be empty.", "clientInstanceId"));
    }
    Ok(())
}
