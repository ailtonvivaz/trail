//! The private frameworks loaded once and the booted `SimDevice` they resolve.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::IosSimulatorToolchainResolver;
use trail_ios_toolchain::native::{IosSimulatorPrivateFrameworks, PlatformObject, resolve_simulator_device};

/// Runs a blocking call off the async workers.
pub(crate) async fn blocking<T: Send + 'static>(
    body: impl FnOnce() -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    match tokio::task::spawn_blocking(body).await {
        Ok(result) => result,
        Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
        Err(_) => Err(TrailError::new(TrailErrorCode::Internal, "The Simulator call was cancelled.")),
    }
}

pub(crate) struct DeviceResolver {
    with_simulator_kit: bool,
    frameworks: Option<IosSimulatorPrivateFrameworks>,
}

impl DeviceResolver {
    pub(crate) fn new(with_simulator_kit: bool) -> Self {
        Self { with_simulator_kit, frameworks: None }
    }

    /// The frameworks, loaded on first use; a failure carries `unavailable_code`.
    pub(crate) async fn frameworks(
        &mut self,
        unavailable_code: TrailErrorCode,
    ) -> TrailResult<IosSimulatorPrivateFrameworks> {
        if let Some(frameworks) = &self.frameworks {
            return Ok(frameworks.clone());
        }
        let with_simulator_kit = self.with_simulator_kit;
        let loaded = blocking(move || {
            IosSimulatorPrivateFrameworks::load_active(with_simulator_kit, &IosSimulatorToolchainResolver::default())
                .map_err(|error| error.trail_error(unavailable_code))
        })
        .await?;
        self.frameworks = Some(loaded.clone());
        Ok(loaded)
    }

    /// The booted device.
    pub(crate) async fn resolve(
        &mut self,
        udid: &str,
        unavailable_code: TrailErrorCode,
    ) -> TrailResult<PlatformObject> {
        let frameworks = self.frameworks(unavailable_code).await?;
        let udid = udid.to_owned();
        blocking(move || resolve_simulator_device(&udid, &frameworks.toolchain, true, unavailable_code)).await
    }

    /// The booted device for HID input, which says so when it is not booted.
    pub(crate) async fn resolve_for_input(&mut self, udid: &str) -> TrailResult<PlatformObject> {
        self.resolve(udid, TrailErrorCode::InputUnsupported).await.map_err(|error| {
            if error.code == TrailErrorCode::DeviceNotReady {
                TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator is not booted for HID input.")
                    .retryable(true)
            } else {
                error
            }
        })
    }
}
