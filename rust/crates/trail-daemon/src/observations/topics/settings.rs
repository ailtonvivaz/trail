//! What a person chose for the whole daemon: quitting, Captures, toolsets, physical devices and the
//! saved Deep Links of an application.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode};
use trail_daemon_application::DaemonApplication;
use trail_remote::RemoteAccessService;

use super::{CORRELATION, VERSION, global_state, refuse_parameters, signaled_feed};
use crate::observations::{ObservationTopicDescriptor, ObservationTopicRegistry, StateObservationFeed};

/// The listener holds the registry, so the registry must not keep its service alive.
pub(in crate::observations) fn remote_access(service: &Arc<RemoteAccessService>) -> ObservationTopicDescriptor {
    let service = Arc::downgrade(service);
    global_state("remoteAccess", move |key| {
        refuse_parameters(key)?;
        let reads = service.upgrade().ok_or_else(|| crate::transport::not_served_error("remoteAccess"))?;
        let signals = reads.clone();
        signaled_feed(
            "remoteAccess",
            None,
            Duration::ZERO,
            move || signals.changes(),
            move || {
                let service = reads.clone();
                async move {
                    let mut snapshot = service.snapshot(service.now()).await?;
                    // Changes are shared and replayable. Even comparison codes for links stay out.
                    snapshot.pairing_session = None;
                    snapshot.pairing_url = None;
                    for request in &mut snapshot.pending_requests {
                        request.confirmation_code.clear();
                    }
                    Ok(trail_daemon_operations::access_status(&snapshot, trail_wire::metadata(CORRELATION, VERSION)))
                }
            },
        )
    })
}

/// `quitSettings` (global, state): what quitting does (`QuitSettingsResponse` shape). Pushed by the
/// store at each change from any surface; never read on a timer.
pub(super) fn quit_settings(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("quitSettings", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        signaled_feed(
            "quitSettings",
            None,
            Duration::ZERO,
            move || signals.quit_settings().changes(),
            move || {
                let application = reads.clone();
                async move {
                    let settings = application.quit_settings().settings();
                    Ok(trail_wire::quit_settings_response(&settings, CORRELATION, VERSION))
                }
            },
        )
    })
}

/// `captureSettings` (global, state): the capture settings and the System Audio permission
/// (`CaptureSettings` shape). Pushed by the store at each change from any surface; never read on a
/// timer.
pub(super) fn capture_settings(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("captureSettings", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        signaled_feed(
            "captureSettings",
            None,
            Duration::ZERO,
            move || signals.capture_settings().changes(),
            move || {
                let application = reads.clone();
                async move {
                    let state = application.capture_settings().state();
                    Ok(trail_wire::capture_settings_response(&state, CORRELATION, VERSION))
                }
            },
        )
    })
}

/// `toolsets` (global, state): which toolsets are enabled (`ToolsetsResponse` shape). Pushed by the
/// store at each change from any surface; never read on a timer.
pub(super) fn toolsets(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("toolsets", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        signaled_feed(
            "toolsets",
            None,
            Duration::ZERO,
            move || signals.toolsets().changes(),
            move || {
                let application = reads.clone();
                async move {
                    let settings = application.toolsets().settings();
                    Ok(trail_wire::toolsets_response(&settings, CORRELATION, VERSION))
                }
            },
        )
    })
}

/// `physicalDevicePreferences` (global, state): the daemon-wide settings of physical devices (Wi-Fi
/// on plug). A snapshot on subscribing, then one value per change, from whichever surface changed
/// them; nothing is read on a timer.
pub(super) fn physical_device_preferences(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("physicalDevicePreferences", move |key| {
        refuse_parameters(key)?;
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let application = application.clone();
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut changes = application.physical_device_preferences().changes().await;
                    while let Some(preferences) = changes.next().await {
                        values.send(trail_wire::physical_device_preferences(&preferences, CORRELATION, VERSION));
                    }
                    Ok(())
                }))
            })
        })))
    })
}

/// `deepLinks` (global, state): one application's saved Deep Links as the saved Deep Links list
/// answers them. The library lives in the daemon's data folder and only the daemon writes it: read
/// after every link saved or deleted through the daemon (any client), plus a 30 s safety read.
/// Params: `applicationId` (required).
pub(super) fn deep_links(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("deepLinks", move |key| {
        let application_id = match key.parameters.get("applicationId") {
            Some(application_id) if key.parameters.len() == 1 && !application_id.is_empty() => application_id.clone(),
            _ => {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "The deepLinks topic takes exactly one parameter, applicationId.",
                )
                .detail("field", "applicationId")
                .into());
            }
        };
        let (signals, reads) = (application.clone(), application.clone());
        let signaled_id = application_id.clone();
        signaled_feed(
            "deepLinks",
            Some(Duration::from_secs(30)),
            Duration::from_millis(150),
            move || signals.deep_link_changes(&signaled_id),
            move || {
                let (application, application_id) = (reads.clone(), application_id.clone());
                async move {
                    let links = application.saved_deep_links(&application_id)?;
                    Ok(trail_wire::saved_deep_links(&links, CORRELATION, VERSION))
                }
            },
        )
    })
}

/// `networkSharing` (global, state): network sharing's state (`NetworkSharingStatus` shape). Pushed
/// by the service at each change; never read on a timer.
pub(super) fn network_sharing(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("networkSharing", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        signaled_feed(
            "networkSharing",
            None,
            Duration::ZERO,
            move || signals.network_sharing().changes(),
            move || {
                let application = reads.clone();
                async move {
                    let snapshot = application.network_sharing().snapshot()?;
                    Ok(trail_wire::network_sharing_status_response(&snapshot, CORRELATION, VERSION))
                }
            },
        )
    })
}

/// `webMirror` (global, state): whether the mirror page is on and answers (`WebMirrorStatus` shape).
/// Pushed by the service at each change; never read on a timer.
pub(super) fn web_mirror(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("webMirror", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        signaled_feed(
            "webMirror",
            None,
            Duration::ZERO,
            move || signals.web_mirror().changes(),
            move || {
                let application = reads.clone();
                async move {
                    let snapshot = application.web_mirror().snapshot();
                    Ok(trail_wire::web_mirror_status_response(&snapshot, CORRELATION, VERSION))
                }
            },
        )
    })
}
