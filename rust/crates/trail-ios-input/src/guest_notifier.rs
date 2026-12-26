//! Posts guest Darwin notifications (e.g. `com.apple.UIKit.SimulatorShake`) in process through
//! CoreSimulator, so an interaction never pays the `simctl spawn` floor. CoreSimulator is loaded on
//! first use and the booted device resolved once per Session generation.

use std::sync::Arc;

use async_trait::async_trait;
use tokio::sync::Mutex;
use trail_base::{TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::{PlatformObject, post_darwin_notification};

use crate::booted_device::DeviceResolver;

/// Replaces the live CoreSimulator path in tests.
#[async_trait]
pub trait IosSimulatorNotificationPosting: Send + Sync {
    async fn post(&self, name: &str) -> TrailResult<()>;
}

pub struct IosSimulatorGuestNotifier {
    udid: String,
    injected: Option<Arc<dyn IosSimulatorNotificationPosting>>,
    live: Mutex<(DeviceResolver, Option<PlatformObject>)>,
}

impl IosSimulatorGuestNotifier {
    pub const SHAKE: &'static str = "com.apple.UIKit.SimulatorShake";

    pub fn new(udid: impl Into<String>, injected: Option<Arc<dyn IosSimulatorNotificationPosting>>) -> Self {
        Self { udid: udid.into(), injected, live: Mutex::new((DeviceResolver::new(false), None)) }
    }

    pub async fn post(&self, name: &str) -> TrailResult<()> {
        if let Some(injected) = &self.injected {
            return injected.post(name).await;
        }
        let mut live = self.live.lock().await;
        let device = match &live.1 {
            Some(device) => device.clone(),
            None => {
                let device = live.0.resolve(&self.udid, TrailErrorCode::CapabilityUnavailable).await?;
                live.1 = Some(device.clone());
                device
            }
        };
        let name = name.to_owned();
        crate::booted_device::blocking(move || post_darwin_notification(&name, &device)).await
    }
}
