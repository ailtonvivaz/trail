//! The status bar through the host's CoreSimulator, in process (milliseconds; `simctl status_bar`
//! pays a process launch per minute instead).
//!
//! Measured on iOS 27.2: the time takes text, shown as is (but minute 00 is refused), or an ISO
//! 8601 date with fractional seconds, which CoreSimulator writes in the Mac's zone and 24 hours;
//! any other ISO form is refused. Trail always sends the ISO form. `clearStatusBarOverrides:`
//! honours only its "everything" bit, so clearing the time alone reads the other overrides first
//! and draws them again.

use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::{IosSimulatorPrivateFrameworks, PlatformObject, resolve_simulator_device};
use trail_ios_toolchain::{IosSimulatorToolchain, IosSimulatorToolchainResolver};

use crate::native;
use crate::status_bar_clock::IosSimulatorStatusBarOverriding;

#[derive(Clone, Default)]
pub struct IosSimulatorCoreSimulatorStatusBar {
    toolchain: Arc<Mutex<Option<IosSimulatorToolchain>>>,
}

impl IosSimulatorCoreSimulatorStatusBar {
    fn device(&self, udid: &str) -> TrailResult<PlatformObject> {
        let cached = self.toolchain.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let toolchain = match cached {
            Some(toolchain) => toolchain,
            None => {
                let loaded =
                    IosSimulatorPrivateFrameworks::load_active(false, &IosSimulatorToolchainResolver::default())
                        .map_err(|error| error.trail_error(TrailErrorCode::CapabilityUnavailable))?;
                *self.toolchain.lock().unwrap_or_else(PoisonError::into_inner) = Some(loaded.toolchain.clone());
                loaded.toolchain
            }
        };
        resolve_simulator_device(udid, &toolchain, true, TrailErrorCode::CapabilityUnavailable)
    }

    async fn blocking(&self, work: impl FnOnce(&Self) -> TrailResult<()> + Send + 'static) -> TrailResult<()> {
        let bar = self.clone();
        tokio::task::spawn_blocking(move || work(&bar)).await.map_err(|error| {
            TrailError::new(TrailErrorCode::Internal, "The status bar change did not finish.")
                .detail("cause", error.to_string())
        })?
    }
}

#[async_trait]
impl IosSimulatorStatusBarOverriding for IosSimulatorCoreSimulatorStatusBar {
    async fn override_time(&self, text: &str, udid: &str) -> TrailResult<()> {
        let (text, udid) = (text.to_owned(), udid.to_owned());
        self.blocking(move |bar| native::override_status_bar_time(&bar.device(&udid)?, &text)).await
    }

    async fn clear_time(&self, udid: &str) -> TrailResult<()> {
        let udid = udid.to_owned();
        self.blocking(move |bar| native::clear_status_bar_time(&bar.device(&udid)?)).await
    }
}
