use std::sync::Arc;

use async_trait::async_trait;

use crate::native::LiveSimulatorKitRuntime;
use crate::stream::SimulatorKitFramebufferRuntime;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosSimulatorDisplayObservation {
    Attached,
    /// CoreSimulator resolved the booted device and its IO ports carry no framebuffer display.
    Absent,
    /// The probe could not look (no SimulatorKit, device unknown to CoreSimulator, not booted).
    Inconclusive(String),
}

#[async_trait]
pub trait IosSimulatorDisplayProbing: Send + Sync {
    async fn observe(&self, udid: &str) -> IosSimulatorDisplayObservation;
}

/// Reads the booted Simulator's framebuffer display ports in process, the same IO ports the
/// SimulatorKit stream registers on.
///
/// Xcode 27 can boot a guest without its display when the boot races another Simulator's
/// shutdown: no `SimRenderServer` serves the new device, SpringBoard aborts in
/// `FBSDisplayMonitor` in a loop and `simctl bootstatus` still reports a finished boot. Only a
/// restart heals it, so the adapter acts on `Absent` alone and never on doubt.
#[derive(Clone)]
pub struct IosSimulatorFramebufferDisplayProbe {
    runtime: Arc<dyn SimulatorKitFramebufferRuntime>,
}

impl Default for IosSimulatorFramebufferDisplayProbe {
    fn default() -> Self {
        Self::with_runtime(Arc::new(LiveSimulatorKitRuntime::default()))
    }
}

impl IosSimulatorFramebufferDisplayProbe {
    pub fn with_runtime(runtime: Arc<dyn SimulatorKitFramebufferRuntime>) -> Self {
        Self { runtime }
    }
}

fn look(runtime: &dyn SimulatorKitFramebufferRuntime, udid: &str) -> IosSimulatorDisplayObservation {
    use IosSimulatorDisplayObservation::{Absent, Attached, Inconclusive};
    let observed = runtime.load_frameworks().and_then(|developer_directory| {
        let Some(device) = runtime.resolve_device(udid, &developer_directory)? else {
            return Ok(Inconclusive("CoreSimulator does not know the device.".to_owned()));
        };
        if runtime.device_state(&device)? != "Booted" {
            return Ok(Inconclusive("The device is not booted.".to_owned()));
        }
        let descriptors = runtime.framebuffer_descriptors(&runtime.io_client(&device)?)?;
        Ok(if descriptors.is_empty() { Absent } else { Attached })
    });
    observed.unwrap_or_else(|error| Inconclusive(error.to_string()))
}

#[async_trait]
impl IosSimulatorDisplayProbing for IosSimulatorFramebufferDisplayProbe {
    async fn observe(&self, udid: &str) -> IosSimulatorDisplayObservation {
        let runtime = self.runtime.clone();
        let udid = udid.to_owned();
        tokio::task::spawn_blocking(move || look(&*runtime, &udid))
            .await
            .unwrap_or_else(|error| IosSimulatorDisplayObservation::Inconclusive(error.to_string()))
    }
}
