//! Installs an app on a physical iPhone or iPad with `devicectl device install app` (CoreDevice).

use std::path::Path;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode};
use trail_ios_device_contracts::{
    IosDeviceHostInstallError, IosDeviceHostInstallFailure, IosDeviceHostInstallInterruption,
    IosDeviceHostInstallResult, IosDeviceHostInstalling,
};
use trail_ios_toolchain::SharedCommandExecutor;
use trail_logging::{Area, Logger};
use trail_runtime::SessionComponentFailure;

use super::XcrunDevicectl;

static LOG: Logger = Logger::new(Area::Daemon, "devicectl-install");

/// For `.app` folders and `.ipa` files. Without Xcode it reports `Unavailable` and runs nothing.
///
/// `devicectl` is told the install limit with `--timeout`, and the process gets a little more, so
/// the tool's own bound ends a stuck install with its own message before the hard bound abandons
/// it. Only an answer of "not there" is `Unavailable`: a lookup that times out is a retryable error
/// and installs nothing.
pub(in crate::boot) struct XcrunDevicectlInstaller {
    devicectl: XcrunDevicectl,
}

impl XcrunDevicectlInstaller {
    /// The same as the device services' own limit.
    pub(super) const INSTALL_LIMIT: Duration = Duration::from_secs(300);
    pub(super) const HARD_BOUND_GRACE: Duration = Duration::from_secs(15);
    const LOCATE_TIMEOUT: Duration = Duration::from_secs(8);

    pub(in crate::boot) fn new(executor: SharedCommandExecutor) -> Self {
        Self { devicectl: XcrunDevicectl { executor } }
    }

    /// The device by UDID, `-q` for a quiet console, the limit, the artifact last.
    fn arguments(artifact: &Path, device_udid: &str) -> Vec<String> {
        let limit = Self::INSTALL_LIMIT.as_secs().to_string();
        let artifact = artifact.to_string_lossy();
        ["device", "install", "app", "--device", device_udid, "-q", "--timeout", &limit, &artifact]
            .map(str::to_owned)
            .to_vec()
    }
}

/// A lookup that did not answer says nothing about Xcode, and nothing reached the device: no
/// install is attempted, on either route.
fn locating(error: TrailError) -> IosDeviceHostInstallError {
    if error.code != TrailErrorCode::Timeout {
        return IosDeviceHostInstallError::Unexpected(error);
    }
    LOG.debug("locating devicectl timed out; the install was not attempted", &[]);
    IosDeviceHostInstallError::Unexpected(
        TrailError::new(
            TrailErrorCode::Timeout,
            "The host's install tool did not answer in time, so nothing was installed. The Mac may be busy; retry.",
        )
        .retryable(true)
        .detail("operation", "locate_devicectl")
        .generation_intact(),
    )
}

fn installing(error: TrailError) -> IosDeviceHostInstallError {
    match error.code {
        TrailErrorCode::Cancelled => {
            IosDeviceHostInstallError::Interrupted(IosDeviceHostInstallInterruption::Cancelled)
        }
        TrailErrorCode::Timeout => IosDeviceHostInstallError::Interrupted(IosDeviceHostInstallInterruption::TimedOut),
        _ => IosDeviceHostInstallError::Unexpected(error),
    }
}

#[async_trait]
impl IosDeviceHostInstalling for XcrunDevicectlInstaller {
    async fn install(
        &self,
        artifact_url: &Path,
        device_udid: &str,
    ) -> Result<IosDeviceHostInstallResult, IosDeviceHostInstallError> {
        if !self.devicectl.is_available(Self::LOCATE_TIMEOUT).await.map_err(locating)? {
            return Ok(IosDeviceHostInstallResult::Unavailable);
        }
        let run = self
            .devicectl
            .run(Self::arguments(artifact_url, device_udid), Self::INSTALL_LIMIT + Self::HARD_BOUND_GRACE)
            .await
            .map_err(installing)?;
        if run.termination.succeeded() {
            return Ok(IosDeviceHostInstallResult::Installed);
        }
        Ok(IosDeviceHostInstallResult::Failed(IosDeviceHostInstallFailure {
            termination: run.termination.to_string(),
            output_json: run.json,
            standard_error: run.standard_error,
        }))
    }
}

#[async_trait]
impl trail_ios_device::IosDevicePreparing for XcrunDevicectlInstaller {
    async fn check_available(&self) -> trail_base::TrailResult<()> {
        match self.devicectl.is_available(Self::LOCATE_TIMEOUT).await {
            Ok(true) => return Ok(()),
            Ok(false) => {}
            Err(error) if error.code == TrailErrorCode::Cancelled => return Err(error),
            Err(error) if error.code == TrailErrorCode::Timeout => {
                return Err(TrailError::new(
                    TrailErrorCode::Timeout,
                    "Checking for Xcode timed out. Check its command line tools and try again.",
                )
                .retryable(true)
                .detail("reason", "ddi_prepare_timeout"));
            }
            Err(error) => LOG.debug("Could not locate devicectl", &[("error", trail_logging::LogValue::error(&error))]),
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Install Xcode and select its command line tools in Xcode Settings › Locations.",
        )
        .detail("reason", "xcode_required"))
    }

    async fn mount(&self, udid: &str) -> trail_base::TrailResult<()> {
        let arguments = ["device", "info", "ddiServices", "--device", udid].map(str::to_owned).to_vec();
        let result = self.devicectl.run(arguments, Duration::from_secs(120)).await;
        match result {
            Ok(output) if output.termination.succeeded() => Ok(()),
            Err(error) if error.code == TrailErrorCode::Cancelled => Err(error),
            Err(error) if error.code == TrailErrorCode::Timeout => Err(TrailError::new(
                TrailErrorCode::Timeout,
                "Xcode timed out preparing the iPhone. Reconnect it, unlock it and try again.",
            )
            .retryable(true)
            .detail("reason", "ddi_prepare_timeout")),
            failure => {
                if let Err(error) = failure {
                    LOG.debug(
                        "Could not start device preparation",
                        &[("error", trail_logging::LogValue::error(&error))],
                    );
                }
                Err(TrailError::new(TrailErrorCode::DeviceNotReady,
                    "Xcode could not prepare the iPhone. Unlock it, check that Xcode supports this iOS version and try again.")
                    .retryable(true).detail("reason", "ddi_mount_failed"))
            }
        }
    }
}
