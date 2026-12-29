//! The Capture gallery.

use std::sync::Arc;
use std::time::Duration;

use trail_api as api;
use trail_base::{TrailResult, merged_signals};
use trail_daemon_application::DaemonApplication;

use super::{CORRELATION, VERSION, global_state, signaled_feed};
use crate::observations::ObservationTopicDescriptor;

/// `captures` (global, state): the Capture gallery as `POST /v0/captures/list` answers it with no
/// filter, newest first. Read when the daemon changes the gallery (a Capture saved, a video started
/// or stopped, a manifest rewritten, an import, a delete) and when a package comes or goes in the
/// gallery folder outside Trail. The safety read is 5 min with the folder watched, 30 s on a host
/// without folder events.
pub(super) fn captures(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("captures", move |_| {
        let (signals, reading) = (application.clone(), application.clone());
        let watched = application.capture_folder_changes().is_some();
        signaled_feed(
            "captures",
            Some(Duration::from_secs(if watched { 300 } else { 30 })),
            Duration::from_millis(150),
            move || {
                let mut sources = vec![signals.capture_changes()];
                sources.extend(signals.capture_folder_changes());
                merged_signals(sources)
            },
            move || {
                let application = reading.clone();
                async move { list(&application) }
            },
        )
    })
}

fn list(application: &DaemonApplication) -> TrailResult<api::CaptureListResponse> {
    let captures = application.list_captures(None, None)?;
    Ok(api::CaptureListResponse {
        page_scans: Some(
            application
                .page_scans(None)
                .into_iter()
                .map(|(device_id, pages)| api::PageScan { device_id, pages: pages.into() })
                .collect(),
        ),
        captures: captures.iter().map(trail_wire::capture).collect::<TrailResult<_>>()?,
        metadata: trail_wire::metadata(CORRELATION, VERSION),
    })
}
