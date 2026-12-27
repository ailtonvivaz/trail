//! The Capture gallery.

use std::path::Path;

use trail_base::{Buffering, DeviceId, EventStream, OwnedTask, TrailResult, event_stream};
use trail_daemon_services::{
    DaemonCaptureExport, DaemonCaptureExportOptions, DaemonCaptureKind, DaemonCaptureReference, DaemonCaptureStatus,
    DaemonTimedCaptureView,
};
use trail_host::{DirectoryWatch, DirectoryWatchEvent};
use trail_logging::LogValue;
use trail_runtime::SessionOwnerRequest;

use super::DaemonApplication;
use crate::features::captures::ScreenReaderSpeechBatches;
use crate::platform_signals::LOG;

impl DaemonApplication {
    /// Captures the device into the gallery: an image is taken and saved at once; a video records
    /// until it is stopped. Its preview and the app's name and version are filled in after it
    /// returns. `application_id`: the app the client says the Capture is of; else the focused one.
    pub async fn start_capture(
        &self,
        device_id: &DeviceId,
        kind: DaemonCaptureKind,
        application_id: Option<String>,
        device_sound: Option<bool>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonCaptureStatus> {
        let _work = self.admit_work()?;
        // The instance stream has no audio track. A device sound preference is not a request
        // to start a sound source on the host.
        if device_id.is_instance() && kind == DaemonCaptureKind::Video && device_sound == Some(true) {
            return Err(trail_base::TrailError::new(
                trail_base::TrailErrorCode::CapabilityUnavailable,
                "An app instance can record video without sound. Turn off device sound for this video.",
            )
            .detail("reason", "instance_video_sound"));
        }
        // One rule for every surface: the per-recording override, else the setting.
        let sound = !device_id.is_instance() && self.capture_settings.effective_sound(device_sound);
        self.captures.start(self, device_id, kind, application_id, sound, owner).await
    }

    pub async fn stop_capture(&self, capture_id: &str) -> TrailResult<DaemonCaptureStatus> {
        let _work = self.admit_work()?;
        self.captures.stop(capture_id, self.weak()).await
    }

    pub fn append_capture_views(&self, device_id: &DeviceId, views: &[DaemonTimedCaptureView]) -> TrailResult<usize> {
        let _work = self.admit_work()?;
        Ok(self.captures.append_views(device_id, views))
    }

    pub fn read_capture(&self, reference: &DaemonCaptureReference) -> TrailResult<DaemonCaptureStatus> {
        self.require_admission()?;
        self.captures.read(reference)
    }

    /// The Capture and whether it was copied.
    pub fn import_capture(&self, path: &Path) -> TrailResult<(DaemonCaptureStatus, bool)> {
        let _work = self.admit_work()?;
        self.captures.import(path)
    }

    pub async fn export_capture(
        &self,
        reference: &DaemonCaptureReference,
        options: DaemonCaptureExportOptions,
        export_id: Option<&str>,
    ) -> TrailResult<DaemonCaptureExport> {
        let _work = self.admit_work()?;
        self.captures.export(reference, options, export_id).await
    }

    pub async fn delete_captures(&self, capture_ids: &[String]) -> TrailResult<Vec<String>> {
        let _work = self.admit_work()?;
        Ok(self.captures.delete(capture_ids).await)
    }

    pub fn list_captures(
        &self,
        device_id: Option<&DeviceId>,
        kind: Option<DaemonCaptureKind>,
    ) -> TrailResult<Vec<DaemonCaptureStatus>> {
        self.require_admission()?;
        Ok(self.captures.list(device_id, kind, self.weak()))
    }

    /// Draws again the previews an older daemon drew; for the daemon's start.
    pub async fn refresh_stale_previews(&self) -> TrailResult<()> {
        self.require_admission()?;
        self.captures.refresh_stale_previews(self).await
    }

    /// The daemon's one reader of each screen reader journal, so recordings keep what it says.
    pub fn share_screen_reader_speech(&self, speech: ScreenReaderSpeechBatches) {
        self.captures.share_speech(speech);
    }

    /// A signal per change of the Capture gallery made through this daemon.
    pub fn capture_changes(&self) -> EventStream<()> {
        self.captures.changes()
    }

    /// A signal when a package comes or goes in the gallery folder, whoever did it; `None` on a
    /// host without folder events.
    pub fn capture_folder_changes(&self) -> Option<EventStream<()>> {
        let folder = self.captures.folder();
        let watched = std::fs::create_dir_all(folder).and_then(|()| DirectoryWatch::start(folder));
        let mut watch = match watched {
            Ok(watch) => watch,
            Err(error) => {
                LOG.debug("The Capture gallery is not watched", &[("cause", LogValue::error(&error))]);
                return None;
            }
        };
        let (sender, changes) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let relay = OwnedTask::spawn(async move {
            loop {
                match watch.next().await {
                    Ok(event) => {
                        relayed.send(());
                        if event == DirectoryWatchEvent::MovedOrRemoved {
                            break;
                        }
                    }
                    Err(error) => {
                        LOG.debug("The Capture gallery watch failed", &[("cause", LogValue::error(&error))]);
                        break;
                    }
                }
            }
            relayed.finish();
        });
        sender.on_termination(move |_| drop(relay));
        Some(changes)
    }
}
