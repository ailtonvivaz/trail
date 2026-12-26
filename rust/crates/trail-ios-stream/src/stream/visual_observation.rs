//! The two subscriptions a hub hands out.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Weak};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{PlatformVisualObservationSubscription, PlatformVisualSample};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamEvent, ScreenStreamTerminal};

use super::mailbox::BoundedScreenStreamMailbox;
use super::stream_hub::HubCore;

pub(super) struct HubScreenStreamSubscription {
    pub(super) mailbox: Arc<BoundedScreenStreamMailbox>,
    pub(super) hub: Weak<HubCore>,
    pub(super) identifier: u64,
    pub(super) cancelled: AtomicBool,
}

#[async_trait]
impl PlatformScreenStreamSubscription for HubScreenStreamSubscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        self.mailbox.next().await
    }

    fn request_keyframe(&self) {
        self.mailbox.request_keyframe();
    }

    fn cancel(&self) {
        if self.cancelled.swap(true, Ordering::AcqRel) {
            return;
        }
        PlatformScreenStreamSubscription::cancel(&*self.mailbox);
        if let Some(hub) = self.hub.upgrade() {
            HubCore::remove_video_subscriber(&hub, self.identifier);
        }
    }
}

pub(super) struct HubVisualObservationSubscription {
    pub(super) hub: Weak<HubCore>,
    pub(super) identifier: u64,
    pub(super) cancelled: AtomicBool,
}

#[async_trait]
impl PlatformVisualObservationSubscription for HubVisualObservationSubscription {
    async fn latest(&self) -> TrailResult<PlatformVisualSample> {
        if self.cancelled.load(Ordering::Acquire) {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "The visual observation subscription is closed."));
        }
        let Some(hub) = self.hub.upgrade() else {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "Visual observation is closed."));
        };
        hub.latest_visual_sample(self.identifier).await
    }

    fn cancel(&self) {
        if self.cancelled.swap(true, Ordering::AcqRel) {
            return;
        }
        if let Some(hub) = self.hub.upgrade() {
            HubCore::remove_visual_subscriber(&hub, self.identifier);
        }
    }
}
