//! A cold Core Media IO open can switch a physical iPhone or iPad's USB configuration,
//! retiring the Session before the device gives us its screen.

use std::time::Duration;

use trail_base::{
    DeviceId, DeviceNamespace, RuntimeClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline,
};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "screen-stream");

const USB_RECONFIGURATION_LIMIT: Duration = Duration::from_secs(8);
const USB_RECONFIGURATION_RETRY: Duration = Duration::from_millis(250);

/// Where the open failed determines whether trying again could repeat a recording.
pub enum ScreenOpenFailure {
    Mirror(TrailError),
    VideoSession(TrailError),
    VideoStart(TrailError),
}

impl ScreenOpenFailure {
    pub(crate) fn error(&self) -> &TrailError {
        match self {
            Self::Mirror(error) | Self::VideoSession(error) | Self::VideoStart(error) => error,
        }
    }

    fn can_retry(&self, recovering: bool) -> bool {
        let error = self.error();
        let switched = error.detail_value("reason") == Some("cmio_usb_reconfiguration");
        match self {
            Self::Mirror(_) if !recovering => switched || error.code == TrailErrorCode::SessionStale,
            Self::Mirror(_) | Self::VideoSession(_) => recovering && error.retryable,
            // SessionStale can also mean the provider started a recording but lost its
            // lease during registration. Only CMIO's explicit pre-recording failure is safe.
            Self::VideoStart(_) => switched && error.code == TrailErrorCode::DeviceNotReady && error.retryable,
        }
    }
}

/// Each attempt opens a fresh lease for the same owner and releases it on failure.
/// The window starts at the first USB switch and never extends across attempts.
pub async fn open_screen_with_usb_recovery<T, F: Future<Output = Result<T, ScreenOpenFailure>>>(
    device: &DeviceId,
    clock: &dyn RuntimeClock,
    mut open: impl FnMut() -> F,
) -> TrailResult<T> {
    let mut deadline = None;
    loop {
        let failure = match open().await {
            Ok(opened) => return Ok(opened),
            Err(failure) => failure,
        };
        let error = failure.error();
        if device.namespace() != DeviceNamespace::IosDevice || !failure.can_retry(deadline.is_some()) {
            return Err(error.clone());
        }
        let now = clock.now();
        let limit = *deadline.get_or_insert_with(|| monotonic_deadline(USB_RECONFIGURATION_LIMIT, now));
        if now >= limit {
            return Err(error.clone());
        }
        LOG.debug(
            "Reopening the screen after USB reconfiguration",
            &[("device", LogValue::public(device.clone())), ("error", LogValue::error(error))],
        );
        // A real clock wakes a little late: the attempt after the last pause still runs.
        clock.sleep_until(monotonic_deadline(USB_RECONFIGURATION_RETRY, now).min(limit)).await;
    }
}
