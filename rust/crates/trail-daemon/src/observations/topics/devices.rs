//! The devices, their Sessions, what this Mac has ready for them and the shell art downloaded.

use std::sync::Arc;
use std::time::Duration;

use serde::Serialize;
use trail_api as api;
use trail_base::TrailResult;
use trail_daemon_application::DaemonApplication;
use trail_device::DeviceDiscoverySnapshot;
use trail_wire::DeviceListContext;

use super::{CORRELATION, VERSION, global_state, signaled_feed};
use crate::observations::{ObservationTopicDescriptor, ObservationTopicRegistry, StateObservationFeed};

/// `devices` (global, state): the device list as `GET /v0/devices` answers it, without the screen
/// readers.
///
/// Who holds or uses each device changes apart from discovery: such a change projects the last
/// discovery again without a new one, and the hub drops a catalog that did not change.
pub(super) fn devices(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("devices", move |_| {
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let application = application.clone();
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut projections = application.device_projection_changes();
                    let mut subscription = application.open_device_observation().await?;
                    let mut last = subscription.initial.clone();
                    values.send(catalog(&last, &application)?);
                    loop {
                        tokio::select! {
                            discovered = subscription.updates.next() => match discovered {
                                Some(discovered) => last = discovered,
                                None => break,
                            },
                            Some(()) = projections.next() => {}
                        }
                        values.send(catalog(&last, &application)?);
                    }
                    subscription.close().await;
                    Ok(())
                }))
            })
        })))
    })
}

/// The use axis and the clients are read from memory at each projection.
fn catalog(
    snapshot: &DeviceDiscoverySnapshot,
    application: &DaemonApplication,
) -> TrailResult<api::DeviceListResponse> {
    let snapshot = &snapshot.clone().without_appium_devices();
    let context = DeviceListContext {
        screen_readers: None,
        holders: Some(&application.device_holders(snapshot)),
        stopping: Some(&application.stopping_device_ids()),
        usage: Some(&application.device_usage_projections()),
    };
    trail_wire::device_list(snapshot, &context, CORRELATION, VERSION)
}

#[derive(Serialize)]
struct SessionsValue {
    snapshots: Vec<api::SessionSnapshot>,
}

/// `sessions` (global, state): the open Sessions.
pub(super) fn sessions(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("sessions", move |_| {
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let application = application.clone();
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut subscription = application.open_session_observation()?;
                    let value = |snapshots: &[_]| SessionsValue {
                        snapshots: snapshots.iter().map(trail_wire::session).collect(),
                    };
                    values.send(value(&subscription.initial_snapshots));
                    while let Some(update) = subscription.updates.next().await {
                        values.send(value(&update.snapshots));
                    }
                    subscription.close().await;
                    Ok(())
                }))
            })
        })))
    })
}

/// `hostReadiness` (global, state): the Doctor's `HostReadinessResponse`, one value on subscribing
/// and one at every change that can alter it. Read again on a signal only; no timer and no safety
/// interval. An unchanged reading is not sent.
pub(super) fn host_readiness(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("hostReadiness", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        signaled_feed(
            "hostReadiness",
            None,
            Duration::from_millis(150),
            move || signals.host_readiness_changes(),
            move || {
                let application = reads.clone();
                async move {
                    let report = application.host_readiness().await?;
                    Ok(trail_wire::host_readiness(&report, CORRELATION, VERSION))
                }
            },
        )
    })
}

#[derive(Clone, PartialEq, Serialize)]
struct DeviceArtValue {
    profiles: Vec<String>,
}

/// `deviceArt` (global, state): the hardware profiles whose shell art Trail downloaded into its data
/// folder. A frame request never waits for that download; a client whose frame or fold model was
/// missing the art resolves it again when its profile appears here. Read again when a download
/// lands; 300 s safety for a folder removed outside Trail.
pub(super) fn device_art(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("deviceArt", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        signaled_feed(
            "deviceArt",
            Some(Duration::from_secs(300)),
            Duration::from_millis(150),
            move || signals.device_art_changes(),
            move || {
                let application = reads.clone();
                async move { Ok(DeviceArtValue { profiles: application.downloaded_device_art().await }) }
            },
        )
    })
}
