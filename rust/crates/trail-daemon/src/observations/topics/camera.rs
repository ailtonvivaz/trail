//! The device's Camera and the computer's cameras it can be given.

use std::sync::Arc;

use trail_api as api;
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_daemon_application::{DaemonApplication, DaemonCameraState};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};

use super::device_topic::{device_topic, keyed_topic, observer};
use super::{CORRELATION, VERSION, refuse_parameters, state_topic};
use crate::observations::{
    ObservationKey, ObservationPollExceptions, ObservationReading, ObservationTopicDescriptor,
    ObservationTopicRegistry, ObservationTopicScope, StateObservationFeed, device_of,
};

static LOG: Logger = Logger::new(Area::Daemon, "observations");

/// `hostCameras` (device, state): the computer's cameras the device's Camera can use as a webcam source,
/// as `POST /v0/camera-host-catalogs` answers it. Read again when the host tells a camera was
/// plugged in or out; a host that cannot tell leaves that to the safety read. Trail's camera grant
/// has no notification: a catalog read that finds it different signals this topic, and a change
/// nobody asked about shows on the safety read, the `HOST_CAMERAS` poll exception.
pub(super) fn host_cameras(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("hostCameras", move |key| {
        refuse_parameters(key)?;
        let exception = ObservationPollExceptions::HOST_CAMERAS;
        let mut topic = device_topic(&application, "hostCameras", exception.interval, grant_changes, host_catalog);
        topic.poll_exception = Some(exception);
        Ok(topic)
    })
}

async fn grant_changes(
    application: Arc<DaemonApplication>,
    _device_id: DeviceId,
    _key: ObservationKey,
) -> TrailResult<EventStream<()>> {
    Ok(application.host_camera_changes())
}

async fn host_catalog(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    _key: ObservationKey,
) -> TrailResult<api::HostCameraCatalogResponse> {
    let owner = observer(SessionClientKind::Daemon, "tools.camera.host-catalog")?;
    let result = application.list_host_cameras(&device_id, &owner).await?;
    trail_wire::host_camera_catalog(
        &result.device_id,
        &result.session_id,
        result.generation,
        &result.catalog,
        CORRELATION,
        VERSION,
    )
}

/// `camera` (device, state): the Camera health route's payload as a reading, pushed by the
/// daemon's own Camera controller each time a lifecycle operation leaves the device's Camera in a
/// new state. Never read on a timer: a read takes the device's Camera lifecycle slot, so a poll
/// would turn the person's changes into `claimConflict`. Each new observation starts with one
/// fresh health read (never the state held from before, which may be stale).
///
/// A producer that stops on its own between operations on a running device is published only
/// when its provider signals it; the next operation, health read or new observation reports it.
pub(super) fn camera(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("camera", ObservationTopicScope::Device, move |key| {
        let device_id = device_of("camera", key)?;
        refuse_parameters(key)?;
        let owner = observer(SessionClientKind::Daemon, "tools.camera.observe")?;
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, device_id, owner) = (application.clone(), device_id.clone(), owner.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    // Subscribed before the first read: a change published during it is not lost.
                    // The board replays the state it holds first; that one may be stale.
                    let states = application.camera_states();
                    let mut changes = states.changes(&device_id);
                    let held = states.latest(&device_id);
                    // A new app process may reset its simulated camera without a camera operation.
                    let mut restarts = device_id
                        .is_instance()
                        .then(|| application.runtime().instances().app_relaunches(&device_id))
                        .transpose()?;
                    let first = health_reading(&application, &device_id, owner.clone()).await;
                    // A read that failed published nothing: the held state replayed next is the
                    // stale one it was meant to replace, so it is skipped once.
                    let mut skip_held = matches!(first, ObservationReading::Unavailable { .. }) && held.is_some();
                    let mut last = first.clone();
                    values.send(first);
                    loop {
                        let reading = tokio::select! {
                            update = changes.next() => {
                                let Some(state) = update else { break };
                                if std::mem::take(&mut skip_held) && Some(&state) == held.as_ref() {
                                    continue;
                                }
                                ObservationReading::Available { data: value(&state)? }
                            }
                            restart = async {
                                match &mut restarts {
                                    Some(stream) => stream.next().await,
                                    None => std::future::pending().await,
                                }
                            } => {
                                if restart.is_none() { break; }
                                health_reading(&application, &device_id, owner.clone()).await
                            }
                        };
                        if reading != last {
                            last = reading.clone();
                            values.send(reading);
                        }
                    }
                    Ok(())
                }))
            })
        })))
    })
}

/// The observer's fresh health read, or why it could not read. That unavailable reading stays
/// until the next lifecycle operation publishes a state.
async fn health_reading(
    application: &DaemonApplication,
    device_id: &DeviceId,
    owner: SessionOwnerRequest,
) -> ObservationReading<api::CameraRuntimeHealthResponse> {
    let read = async { value(&application.observed_camera_state(device_id, owner).await?) };
    match read.await {
        Ok(data) => ObservationReading::Available { data },
        Err(error) => {
            LOG.debug(
                "Camera topic health reading unavailable",
                &[("device.id", LogValue::id(device_id)), ("error.code", LogValue::public(error.code.as_str()))],
            );
            ObservationReading::unavailable(error.into())
        }
    }
}

fn value(state: &DaemonCameraState) -> TrailResult<api::CameraRuntimeHealthResponse> {
    trail_wire::camera_state(
        &state.device_id,
        &state.session_id,
        state.generation,
        state.healthy,
        &state.runtime,
        CORRELATION,
        VERSION,
    )
}
