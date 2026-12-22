//! Network events: the broker that hands each traffic's live events to the streams following it.

use std::sync::Arc;

use async_trait::async_trait;
use trail_network::NetworkEventBroker;

use crate::{DaemonFeature, ShutdownStage};

pub(crate) struct NetworkEvents {
    pub(crate) broker: Arc<NetworkEventBroker>,
}

impl NetworkEvents {
    pub(crate) fn new(broker: Arc<NetworkEventBroker>) -> Self {
        Self { broker }
    }
}

#[async_trait]
impl DaemonFeature for NetworkEvents {
    fn shutdown_stage(&self) -> ShutdownStage {
        ShutdownStage::NetworkEvents
    }

    /// Every traffic is forgotten and every stream still following one ends.
    async fn shutdown(&self) {
        self.broker.shutdown();
    }
}
