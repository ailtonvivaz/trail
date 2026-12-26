//! A reading of the screen that finds the phone's accessibility daemon frozen restarts it and reads
//! again.
//!
//! An application that waits for the answer to a system dialog, as when it pastes, answers nobody. A
//! reading that comes before the dialog is drawn asks that application, and the daemon behind it stops
//! answering everyone, new connections included, until someone closes the dialog.

use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use futures_util::FutureExt as _;
use trail_base::{TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_accessibility::{
    IosDeviceAccessibilityConfirm, IosDeviceAccessibilityRestartResult, IosDeviceAccessibilityServiceRestart,
    IosDeviceVoiceOverObservation,
};
use trail_ios_device_contracts::IosDeviceServices;
use trail_logging::LogValue;

use super::{IosDeviceSessionConnection, LOG};

#[derive(Default)]
pub(super) struct IosDeviceFrozenAccessibility {
    /// Held while the daemon restarts: readings that froze together share one restart.
    restarting: tokio::sync::Mutex<()>,
    restarts: AtomicU64,
    /// The last restart was not followed by a reading that worked: another one would not help.
    in_vain: AtomicBool,
}

fn is_frozen(error: &TrailError) -> bool {
    error.detail_value("reason") == Some(PhysicalDeviceDiagnostic::AccessibilityServiceUnresponsive.as_str())
}

impl IosDeviceSessionConnection {
    /// `read`, once more after a restart when it found the daemon frozen. For readings someone asked
    /// for: what Trail reads by itself never restarts anything.
    pub(super) async fn reading_past_a_freeze<T, F, Fut>(&self, read: F) -> TrailResult<T>
    where
        F: Fn() -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        let restarts = self.frozen_accessibility.restarts.load(Ordering::SeqCst);
        let mut reading = read().await;
        if reading.as_ref().is_err_and(is_frozen) && self.restart_frozen_accessibility(restarts).await {
            reading = read().await;
        }
        if reading.is_ok() {
            self.frozen_accessibility.in_vain.store(false, Ordering::SeqCst);
        }
        reading
    }

    /// Whether the daemon was restarted since there had been `restarts` of them.
    async fn restart_frozen_accessibility(&self, restarts: u64) -> bool {
        let frozen = &self.frozen_accessibility;
        let _one_at_a_time = frozen.restarting.lock().await;
        if frozen.restarts.load(Ordering::SeqCst) != restarts {
            return true;
        }
        if frozen.in_vain.load(Ordering::SeqCst) {
            LOG.debug("accessibility daemon frozen again after a restart; leaving it", &[]);
            return false;
        }
        // The restart takes VoiceOver down for a moment: whoever uses it decides.
        let voice_over = IosDeviceVoiceOverObservation::attached(self).current().await;
        if voice_over != Some(false) {
            let state = voice_over.map_or("unknown", |_| "on");
            LOG.debug("accessibility daemon frozen; not restarted", &[("voiceOver", LogValue::public(state))]);
            return false;
        }
        frozen.in_vain.store(true, Ordering::SeqCst);
        match self.restart_accessibility_daemon(Arc::new(|_| async { Ok(()) }.boxed())).await {
            Ok(result) => {
                frozen.restarts.fetch_add(1, Ordering::SeqCst);
                LOG.notice(
                    "accessibility daemon frozen; restarted to read the screen",
                    &[
                        ("recovered", LogValue::public(result.recovered)),
                        ("elapsedMs", LogValue::public(result.elapsed_milliseconds)),
                    ],
                );
                result.recovered
            }
            Err(error) => {
                LOG.debug("frozen accessibility daemon could not be restarted", &[("error", LogValue::error(&error))]);
                false
            }
        }
    }

    pub(super) async fn restart_accessibility_daemon(
        &self,
        confirm: IosDeviceAccessibilityConfirm,
    ) -> TrailResult<IosDeviceAccessibilityRestartResult> {
        let services = capability_of::<dyn IosDeviceServices, _>(&self.generation);
        let (Some(remote_ax), Some(services)) = (&self.remote_ax, services) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This device connection offers no accessibility service.",
            )
            .detail("deviceId", self.device_id.as_str()));
        };
        let generation = self.generation.clone();
        IosDeviceAccessibilityServiceRestart {
            services,
            remote_ax: remote_ax.clone(),
            clock: self.clock.clone(),
            device_id: self.device_id.clone(),
            confirm,
            generation_alive: Arc::new(move || generation.is_alive()),
        }
        .restart()
        .await
    }
}
