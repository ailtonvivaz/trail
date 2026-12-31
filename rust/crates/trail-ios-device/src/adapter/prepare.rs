//! Explicit preparation only. Neither discovery nor the Doctor invokes the host tool.

use async_trait::async_trait;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::ReadinessCheckStatus;
use trail_ios_device_link::IosDeviceReadinessChecks as Checks;

use super::{IosDeviceAdapter, locked};

#[async_trait]
pub trait IosDevicePreparing: Send + Sync {
    async fn check_available(&self) -> TrailResult<()>;
    async fn mount(&self, udid: &str) -> TrailResult<()>;
}

impl IosDeviceAdapter {
    fn preparer(&self) -> TrailResult<&dyn IosDevicePreparing> {
        self.parts.preparation.as_deref().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Connect the iPhone to a Mac with Xcode and prepare it there.",
            )
            .detail("reason", "xcode_required")
        })
    }

    async fn image_mounted(&self, id: &DeviceId) -> TrailResult<bool> {
        let phone = self.present_phone(id).await?.ok_or_else(|| Self::not_found(id))?;
        let readiness = self.readiness_checks().readiness(&phone).await?;
        for check in &readiness.checks {
            if check.code == Checks::LOCK_CODE {
                return Err(not_ready("requires_unlock", "Unlock the iPhone and try again."));
            }
            if check.status == ReadinessCheckStatus::Blocked
                && check.code != Checks::DEVELOPER_DISK_IMAGE_CODE
                && let Some(diagnostic) = &check.diagnostic
            {
                return Err(not_ready(&diagnostic.code, &diagnostic.message));
            }
        }
        let status = |code: &str| readiness.checks.iter().find(|c| c.code == code).map(|c| c.status);
        if status(Checks::PAIRING_CODE) != Some(ReadinessCheckStatus::Passed)
            || status(Checks::DEVELOPER_MODE_CODE) != Some(ReadinessCheckStatus::Passed)
        {
            return Err(not_ready(
                "ddi_prerequisites_unknown",
                "Unlock the iPhone, trust this Mac and check Developer Mode in Settings › Privacy & Security.",
            ));
        }
        match status(Checks::DEVELOPER_DISK_IMAGE_CODE) {
            Some(ReadinessCheckStatus::Passed) => Ok(true),
            Some(ReadinessCheckStatus::Blocked) => Ok(false),
            _ => Err(not_ready(
                "ddi_status_unreadable",
                "Trail could not check the developer disk image. Reconnect the unlocked iPhone and try again.",
            )),
        }
    }

    pub(super) async fn check_image_preparation(&self, id: &DeviceId) -> TrailResult<()> {
        let host = self.preparer()?;
        if !self.image_mounted(id).await? {
            host.check_available().await?;
        }
        Ok(())
    }

    pub(super) async fn prepare_image(&self, id: &DeviceId) -> TrailResult<()> {
        let host = self.preparer()?;
        // Trust, Developer Mode and the image can change while the old Session drains.
        if !self.image_mounted(id).await? {
            host.mount(id.native_identifier()).await?;
            if !self.image_mounted(id).await? {
                return Err(not_ready(
                    "ddi_mount_failed",
                    "The developer disk image is still missing. Update Xcode to support this iOS version and try again.",
                ));
            }
        }
        locked(&self.cache).remove(id.native_identifier());
        self.session_changes.signal();
        Ok(())
    }
}

fn not_ready(reason: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, message).retryable(true).detail("reason", reason)
}
