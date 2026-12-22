//! How a device is held: its fold, its rotation lock and the geometry of its screen.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_api as api;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailResult, merged_signals};
use trail_daemon_application::DaemonApplication;
use trail_runtime::SessionClientKind::{Daemon, Unknown};

use super::device_topic::{SAFETY_INTERVAL, device_topic, keyed_topic, observer};
use super::{CORRELATION, VERSION, refuse_parameters};
use crate::locking::locked;
use crate::observations::{ObservationKey, ObservationPollExceptions, ObservationTopicDescriptor, SignaledDeviceTopic};

/// The least time between two signal-driven reads: the Android screen change push fires on every
/// redraw, and one read per 300 ms is enough to follow a turn.
const MINIMUM_READ_SPACING: Duration = Duration::from_millis(300);

/// `fold` (device, state): the same finite read as `POST /v0/device-folds`, read at start, again
/// when the device's fold connection signals a possible change and every 30 s, a net for a source
/// that is down. A device that is not foldable (or is off) is an unavailable reading. A signal that
/// ends (the device restarted, the Session retired) is opened again on a new lease.
pub(super) fn fold(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    SignaledDeviceTopic {
        minimum_read_spacing: MINIMUM_READ_SPACING,
        ..device_topic(application, "fold", SAFETY_INTERVAL, fold_changes, fold_state)
    }
    .descriptor()
}

async fn fold_changes(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    _key: ObservationKey,
) -> TrailResult<EventStream<()>> {
    application.observe_fold_changes(&device_id, &observer(Daemon, "device.fold.observe-changes")?).await
}

async fn fold_state(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    _key: ObservationKey,
) -> TrailResult<api::DeviceFoldResponse> {
    let observation = application.get_device_fold(&device_id, &observer(Daemon, "device.fold.observe")?).await?;
    trail_wire::device_fold(&observation, CORRELATION, VERSION)
}

/// `rotationLock` (device, state): the device's own "rotate automatically" setting. Only a physical
/// Android device has one: every other device answers a constant unavailable reading, read once per
/// subscription and never on a timer. The physical Android device is read again on the Runner's
/// settings push, with a 30 s safety read. While the device is locked since its boot there is no
/// Runner, so no push: the observer reads every second, the `android_locked_runner` poll exception,
/// until the Runner is back.
pub(super) fn rotation_lock(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("rotationLock", move |key| {
        let has_lock =
            key.device_id.as_ref().is_some_and(|device| device.namespace() == DeviceNamespace::AndroidDevice);
        let exception = has_lock.then_some(ObservationPollExceptions::ANDROID_LOCKED_RUNNER);
        let topic =
            device_topic(&application, "rotationLock", SAFETY_INTERVAL, rotation_lock_changes, rotation_lock_state);
        Ok(SignaledDeviceTopic {
            safety_interval: has_lock.then_some(SAFETY_INTERVAL),
            unsignaled_interval: exception.as_ref().map(|exception| exception.interval),
            poll_exception: exception,
            ..topic
        })
    })
}

async fn rotation_lock_changes(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    _key: ObservationKey,
) -> TrailResult<EventStream<()>> {
    if device_id.namespace() != DeviceNamespace::AndroidDevice {
        // A device with no lock has no source to open: an open stream that never signals, not a
        // failing source opened again on a backoff.
        return Ok(merged_signals(Vec::new()));
    }
    let owner = observer(Daemon, "device.rotation-lock.observe-changes")?;
    application.observe_device_rotation_lock_changes(&device_id, &owner).await
}

async fn rotation_lock_state(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    _key: ObservationKey,
) -> TrailResult<api::DeviceRotationLockResponse> {
    let owner = observer(Daemon, "device.rotation-lock.read")?;
    let observation = application.get_device_rotation_lock(&device_id, &owner).await?;
    trail_wire::device_rotation_lock(&observation, CORRELATION, VERSION)
}

/// `screenGeometry` (device, state): the device's screen geometry (viewport, pixel size,
/// orientation, lit display), as `POST /v0/screen-info` reads it. Read again on the daemon's own
/// turns and folds (any client) and on the platform's geometry signal, spaced 300 ms apart, with a
/// 30 s safety read.
pub(super) fn screen_geometry(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("screenGeometry", move |key| {
        refuse_parameters(key)?;
        // One memory per shared observation (per device): never shared between devices.
        let memory = Arc::new(ScreenGeometryMemory::default());
        let topic = device_topic(
            &application,
            "screenGeometry",
            SAFETY_INTERVAL,
            |application, device_id, _| async move {
                let owner = observer(Unknown, "device.screen-geometry.observe-changes")?;
                Ok(application.observe_screen_geometry_changes(&device_id, &owner))
            },
            move |application, device_id, _| {
                let memory = memory.clone();
                async move {
                    let owner = observer(Unknown, "device.screen-geometry.read")?;
                    let info = application.get_screen_info(&device_id, &owner).await?;
                    Ok(memory.settle(trail_wire::screen_info(&info, CORRELATION, VERSION)?))
                }
            },
        );
        Ok(SignaledDeviceTopic { minimum_read_spacing: MINIMUM_READ_SPACING, ..topic })
    })
}

/// The last screen geometry one shared observation sent. A read carries its capture time (and the
/// Session generation it went through), so two reads of an unchanged screen never encode alike; when
/// the geometry is the same, the read answers the value already sent and nothing goes out.
#[derive(Default)]
struct ScreenGeometryMemory {
    last: Mutex<Option<api::ScreenInfoResponse>>,
}

impl ScreenGeometryMemory {
    fn settle(&self, next: api::ScreenInfoResponse) -> api::ScreenInfoResponse {
        let mut last = locked(&self.last);
        match &*last {
            Some(previous) if previous.device_id == next.device_id && previous.geometry == next.geometry => {
                previous.clone()
            }
            _ => last.insert(next).clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use trail_runtime::{ScreenGeometry, ScreenInfo, ScreenRect};

    use super::*;

    fn screen_info(captured_at: u64, width: f64, height: f64) -> api::ScreenInfoResponse {
        let device_id = DeviceId::parse("ios-simulator:screen-geometry-memory").unwrap();
        let viewport = ScreenRect::new(0.0, 0.0, width, height).unwrap();
        let geometry = ScreenGeometry::new(viewport, None, 3.0, None, None, None).unwrap();
        let info = ScreenInfo::new(device_id, geometry, "session", 1, captured_at).unwrap();
        trail_wire::screen_info(&info, CORRELATION, VERSION).unwrap()
    }

    #[test]
    fn an_unchanged_screen_answers_the_reading_already_sent() {
        let memory = ScreenGeometryMemory::default();
        let first = screen_info(1, 402.0, 874.0);
        assert_eq!(memory.settle(first.clone()), first);
        assert_eq!(memory.settle(screen_info(2, 402.0, 874.0)), first);
        let turned = screen_info(3, 874.0, 402.0);
        assert_eq!(memory.settle(turned.clone()), turned);
    }
}
