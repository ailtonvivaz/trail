//! Which groups of tools are enabled in this installation.

use std::collections::BTreeSet;

use trail_api as api;
use trail_client_models::{TrailToolset, TrailToolsetSettings};

use super::send;
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        Ok(send!(self, get_toolsets).into())
    }

    pub async fn set_toolsets(&self, enabled: BTreeSet<TrailToolset>) -> TrailClientResult<TrailToolsetSettings> {
        let request = api::ToolsetsRequest { enabled: TrailToolsetSettings::ids(&enabled) };
        Ok(send!(self, set_toolsets, request).into())
    }
}
