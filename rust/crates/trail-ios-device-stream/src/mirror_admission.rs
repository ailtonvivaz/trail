use std::collections::HashSet;
use std::sync::Arc;

use trail_base::{DeviceId, TrailResult};
use trail_ios_device_contracts::{
    IosDeviceGeneration, IosDeviceMediaFailure, IosDeviceMediaMarker, IosDeviceMirrorError,
};
use trail_logging::{Area, LogValue, Logger};
use uuid::Uuid;

static LOG: Logger = Logger::new(Area::Ios, "device-mirror-admission");

/// Admission: before the mirror opens its stream, read the media server's status (read only).
/// Streams of OUR client sessions left by an earlier daemon (the orphan marker) are stopped by name.
/// Any other stream (another client's, or one whose owner is unknown) is never stopped: the mirror
/// opens its own anyway and the device moves the video to the newest session, as Device Hub, Xcode
/// and DeviceControl do. The other client sees its stream go silent; when one takes the screen back,
/// the hub pauses (`IosDeviceMirrorError::taken`).
pub struct IosDeviceMirrorAdmission {
    pub generation: Arc<dyn IosDeviceGeneration>,
    pub marker: Arc<IosDeviceMediaMarker>,
    pub device_id: DeviceId,
}

impl IosDeviceMirrorAdmission {
    /// Returns how many streams of other clients the device runs (they are left alone).
    pub async fn admit(&self) -> TrailResult<usize> {
        let status = self.generation.media_status().await.map_err(|failure| {
            LOG.debug(
                "device media status could not be read",
                &[("device", LogValue::id(&self.device_id)), ("failure", LogValue::private(format!("{failure:?}")))],
            );
            IosDeviceMirrorError::status(&failure, &self.device_id)
        })?;

        let ours = self.marker.ids();
        let mut orphans: Vec<Uuid> = Vec::new();
        let mut listed: HashSet<&str> = HashSet::new();
        let mut foreign = 0_usize;
        for stream in &status.streams {
            let Some(id) = stream.client_session_id.as_deref() else {
                foreign += 1;
                continue;
            };
            listed.insert(id);
            match Uuid::parse_str(id).ok().filter(|_| ours.contains(id)) {
                Some(orphan) => {
                    if !orphans.contains(&orphan) {
                        orphans.push(orphan);
                    }
                }
                None => foreign += 1,
            }
        }
        // A marked session the device no longer lists is gone: strike it. Only when the answer
        // listed its streams; otherwise nothing is known.
        if status.listed {
            for id in ours.iter().filter(|id| !listed.contains(id.as_str())) {
                // A line that is not a session id names nothing to strike.
                if let Ok(gone) = Uuid::parse_str(id) {
                    self.marker.remove(gone);
                }
            }
        }

        for orphan in orphans {
            let Err(failure) = self.generation.stop_media_session(orphan).await else {
                self.marker.remove(orphan);
                continue;
            };
            LOG.debug(
                "an orphaned media session of ours was not stopped",
                &[("device", LogValue::id(&self.device_id)), ("failure", LogValue::private(format!("{failure:?}")))],
            );
            // Kept: other clients' streams run beside it, and stopping it alone was refused. It dies
            // by its device-side timeout; the new stream takes the screen meanwhile.
            if matches!(failure, IosDeviceMediaFailure::Kept(_)) {
                continue;
            }
            return Err(IosDeviceMirrorError::refused(
                &self.device_id,
                "An earlier mirror of this device is still running and could not be stopped. Retry in a moment.",
                "media_stop_failed",
            ));
        }

        if foreign > 0 || (!status.listed && status.running) {
            LOG.debug(
                "another client's media stream runs on the device; the mirror takes the screen",
                &[
                    ("device", LogValue::id(&self.device_id)),
                    ("foreign", LogValue::public(foreign)),
                    ("listed", LogValue::public(status.listed)),
                ],
            );
        }
        Ok(foreign)
    }
}
