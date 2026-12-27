//! The mirror page the daemon serves to this computer's browsers.

use trail_api as api;
use trail_client_models::TrailWebMirrorStatus;

use super::send;
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn web_mirror(&self) -> TrailClientResult<TrailWebMirrorStatus> {
        Ok(send!(self, get_web_mirror).into())
    }

    pub async fn change_web_mirror(&self, enabled: bool) -> TrailClientResult<TrailWebMirrorStatus> {
        Ok(send!(self, change_web_mirror, api::WebMirrorChangeRequest { enabled }).into())
    }
}
