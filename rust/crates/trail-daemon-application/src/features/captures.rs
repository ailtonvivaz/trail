//! The Capture gallery: images taken, videos being recorded, exports, and what is learned about a
//! Capture after it returns.

use std::collections::{HashMap, HashSet};
use std::io;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError, Weak};
use std::time::SystemTime;

use async_trait::async_trait;
use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared, join_all};
use tokio::sync::{mpsc, watch};
use tokio::task::AbortHandle;
use tokio_util::sync::CancellationToken;
use trail_base::{
    ChangeSignal, ContinuousRuntimeClock, DeviceId, EventStream, OnDrop, TrailError, TrailErrorCode, TrailResult,
};
use trail_daemon_runtime::DaemonRuntimeService;
use trail_daemon_services::{
    CaptureMediaCodec, DaemonCaptureApplication, DaemonCaptureDevice, DaemonCaptureExport, DaemonCaptureExportJob,
    DaemonCaptureExportOptions, DaemonCaptureExports, DaemonCaptureFold, DaemonCaptureFormat, DaemonCaptureFrameArt,
    DaemonCaptureFrameArtLayer, DaemonCaptureImage, DaemonCaptureKind, DaemonCaptureManifest, DaemonCaptureMedia,
    DaemonCapturePhase, DaemonCaptureReference, DaemonCaptureStatus, DaemonCaptureStore, DaemonCaptureView,
    DaemonCaptureWriter, DaemonDeviceFrameStore, DaemonStillStretches, DaemonTimedCaptureView,
    DaemonVideoCaptureController, OpenedSession, PlainVideoExport, ReadScreenReaderSpeech, VideoCaptureSession,
    VideoCaptureSessions,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::MicrophoneEvent;
use trail_runtime::{
    ScreenGeometry, ScreenVideo, ScreenVideoRequest, ScreenVideoStretch, SessionClientKind, SessionOwnerRequest,
    StillStretchHandling,
};
use trail_tools::ScreenReaderUtterance;

use crate::daemon_application::DaemonWork;
use crate::{DaemonApplication, DaemonFeature, DaemonWorkPermit, DeviceTransition, OBSERVER_CLIENT_INSTANCE_ID};

static LOG: Logger = Logger::new(Area::Daemon, "captures");

/// What a device's screen reader says from now on: the daemon's one reader of each speech journal.
pub type ScreenReaderSpeechBatches = Arc<dyn Fn(&DeviceId) -> EventStream<Vec<ScreenReaderUtterance>> + Send + Sync>;

/// The devices as a video uses them.
struct VideoSessions(Arc<DaemonRuntimeService>);

struct VideoSession(OpenedSession);

#[async_trait]
impl VideoCaptureSessions for VideoSessions {
    async fn open_session(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<Arc<dyn VideoCaptureSession>> {
        Ok(Arc::new(VideoSession(self.0.open_session(device_id, owner).await?)))
    }
}

#[async_trait]
impl VideoCaptureSession for VideoSession {
    async fn start_screen_video(&self, request: ScreenVideoRequest) -> TrailResult<ScreenVideo> {
        let access = self.0.handle.access();
        access.start_screen_video(request.directory, request.sound, request.continuing).await
    }

    async fn close(&self) {
        self.0.handle.close();
    }
}

#[derive(Default)]
struct Videos {
    /// Keep the device reserved across a USB switch, even while there is no live lease.
    opening: HashSet<DeviceId>,
    recording: HashMap<DeviceId, DaemonVideoCaptureController>,
    watchers: HashMap<String, AbortHandle>,
    /// The last 3D view a client drew of each foldable device, for its next image.
    drawn_views: HashMap<DeviceId, DaemonCaptureView>,
}

type StillRead = Shared<BoxFuture<'static, Option<Vec<ScreenVideoStretch>>>>;

#[derive(Default)]
struct Stills {
    /// Reads running, per Capture.
    reads: HashMap<String, StillRead>,
    /// Captures waiting in the background read.
    backlog: HashSet<String>,
    /// Captures whose files could not be read, for this daemon's life.
    failures: HashSet<String>,
    /// The background reader, one Capture at a time.
    queue: Option<mpsc::UnboundedSender<DaemonCaptureStatus>>,
}

/// A running export: cancelled at shutdown, and `done` closes when its receipt is written.
struct ExportTask {
    cancel: CancellationToken,
    done: watch::Receiver<()>,
}

pub(crate) struct Captures {
    runtime: Arc<DaemonRuntimeService>,
    store: DaemonCaptureStore,
    /// `None` on a host that cannot draw or read media.
    codec: Option<Arc<dyn CaptureMediaCodec>>,
    /// Every change of the gallery the daemon makes.
    changes: ChangeSignal<i64>,
    exports: Mutex<DaemonCaptureExports>,
    export_tasks: Mutex<HashMap<PathBuf, ExportTask>>,
    scans: Mutex<HashMap<DeviceId, u32>>,
    videos: Mutex<Videos>,
    /// A video can lose its Session before its last segment and manifest are written. Images and
    /// previews also finish writing after the request returns.
    writers: DaemonWork,
    stills: Mutex<Stills>,
    /// Orders the rewrites of manifests at rest, and imports.
    manifests: Mutex<()>,
    speech: OnceLock<ScreenReaderSpeechBatches>,
}

impl Captures {
    pub(crate) fn new(
        runtime: Arc<DaemonRuntimeService>,
        codec: Option<Arc<dyn CaptureMediaCodec>>,
        product_data_directory: &Path,
    ) -> Self {
        let store = DaemonCaptureStore::new(
            trail_host::paths::TrailPaths::new(product_data_directory).captures(),
            product_data_directory.join("capture-exports"),
        );
        let changes = ChangeSignal::default();
        let exports = DaemonCaptureExports::new(store.clone(), changes.clone(), Arc::new(ContinuousRuntimeClock));
        Self {
            runtime,
            store,
            codec,
            changes,
            exports: Mutex::new(exports),
            export_tasks: Mutex::default(),
            scans: Mutex::default(),
            videos: Mutex::default(),
            writers: DaemonWork::default(),
            stills: Mutex::default(),
            manifests: Mutex::default(),
            speech: OnceLock::new(),
        }
    }

    pub(crate) fn share_speech(&self, speech: ScreenReaderSpeechBatches) {
        if self.speech.set(speech).is_err() {
            LOG.debug("Screen reader speech was already shared with the recordings", &[]);
        }
    }

    pub(crate) fn changes(&self) -> EventStream<()> {
        self.changes.changes(None)
    }

    pub(crate) fn folder(&self) -> &Path {
        &self.store.directory
    }

    pub(crate) fn scans(&self) -> MutexGuard<'_, HashMap<DeviceId, u32>> {
        self.scans.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn scan_started(&self, device: &DeviceId) -> TrailResult<()> {
        {
            let mut scans = self.scans();
            if scans.contains_key(device) {
                return Err(scan_busy());
            }
            scans.insert(device.clone(), 0);
        }
        self.changes.notify_all();
        Ok(())
    }

    pub(crate) fn scan_progress(&self, device: &DeviceId, pages: Option<u32>) {
        if let Some(pages) = pages {
            self.scans().insert(device.clone(), pages);
        } else {
            self.scans().remove(device);
        }
        self.changes.notify_all();
    }

    fn videos(&self) -> MutexGuard<'_, Videos> {
        self.videos.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn exports(&self) -> MutexGuard<'_, DaemonCaptureExports> {
        self.exports.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn export_tasks(&self) -> MutexGuard<'_, HashMap<PathBuf, ExportTask>> {
        self.export_tasks.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn stills(&self) -> MutexGuard<'_, Stills> {
        self.stills.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn recording(&self, capture_id: &str) -> Option<DaemonVideoCaptureController> {
        self.videos().recording.values().find(|video| video.capture_id() == capture_id).cloned()
    }

    /// Takes out the video of `capture_id`, no longer watched.
    fn take_recording(&self, capture_id: &str) -> Option<DaemonVideoCaptureController> {
        let mut videos = self.videos();
        if let Some(watcher) = videos.watchers.remove(capture_id) {
            watcher.abort();
        }
        let device_id = videos.recording.iter().find(|(_, video)| video.capture_id() == capture_id)?.0.clone();
        videos.recording.remove(&device_id)
    }

    // Taking.

    pub(crate) async fn start(
        self: &Arc<Self>,
        application: &DaemonApplication,
        device_id: &DeviceId,
        kind: DaemonCaptureKind,
        application_id: Option<String>,
        sound: bool,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonCaptureStatus> {
        let started = match kind {
            DaemonCaptureKind::Image => self.image(application, device_id, application_id, owner).await,
            DaemonCaptureKind::Video => self.video(application, device_id, application_id, sound, owner).await,
        };
        self.changes.notify_all();
        started
    }

    #[allow(clippy::too_many_arguments)]
    async fn new_manifest(
        &self,
        id: &str,
        kind: DaemonCaptureKind,
        created_at: SystemTime,
        device_id: &DeviceId,
        foldable: bool,
        application_id: Option<String>,
        screen: ScreenGeometry,
    ) -> DaemonCaptureManifest {
        let known = self.runtime.known_device(device_id).await;
        DaemonCaptureManifest {
            format_version: DaemonCaptureFormat::CURRENT,
            writer: DaemonCaptureWriter::current(),
            id: id.to_owned(),
            kind,
            title: None,
            created_at,
            device: DaemonCaptureDevice {
                id: Some(device_id.as_str().to_owned()),
                platform: device_id.namespace().platform().as_str().to_owned(),
                kind: device_id.namespace().environment().as_str().to_owned(),
                name: known.as_ref().map(|device| device.name.clone()),
                os: known.as_ref().map(|device| operating_system(&device.runtime)),
                foldable,
                hardware_model: known.and_then(|device| device.hardware_model),
            },
            app: application_id.map(|id| DaemonCaptureApplication { id, name: None, version: None, build: None }),
            screen: Some(screen),
            image: None,
            video: None,
            fold: None,
            view: None,
            frame: None,
            preview: None,
        }
    }

    async fn image(
        self: &Arc<Self>,
        application: &DaemonApplication,
        device_id: &DeviceId,
        requested: Option<String>,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonCaptureStatus> {
        if self.scans().contains_key(device_id) {
            return Err(scan_busy());
        }
        // The focused app is read beside the capture (it is what was in front when the shot was
        // taken).
        let (screen, application_id) = tokio::join!(
            async {
                let screen = self.runtime.capture_screenshot(device_id, owner).await;
                (screen, SystemTime::now())
            },
            async {
                match requested {
                    Some(requested) => Some(requested),
                    None => self.focused_application(device_id, owner).await,
                }
            },
        );
        let (screen, created_at) = (screen.0?, screen.1);
        self.keep_image(application, device_id, application_id, owner, created_at, screen.geometry, &screen.png, None)
            .await
    }

    pub(crate) async fn full_page(
        self: &Arc<Self>,
        application: &DaemonApplication,
        device_id: &DeviceId,
        requested: Option<String>,
        owner: &SessionOwnerRequest,
        request: trail_runtime::ScrollRequest,
    ) -> TrailResult<DaemonCaptureStatus> {
        let application_id = match requested {
            Some(id) => Some(id),
            None => self.focused_application(device_id, owner).await,
        };
        let screen = application.full_page_screenshot(device_id.clone(), owner.clone(), request).await?;
        let result = self
            .keep_image(
                application,
                device_id,
                application_id,
                owner,
                SystemTime::now(),
                screen.geometry,
                &screen.png,
                Some(&screen),
            )
            .await;
        self.changes.notify_all();
        result
    }

    #[allow(clippy::too_many_arguments)]
    async fn keep_image(
        self: &Arc<Self>,
        application: &DaemonApplication,
        device_id: &DeviceId,
        application_id: Option<String>,
        owner: &SessionOwnerRequest,
        created_at: SystemTime,
        geometry: ScreenGeometry,
        png: &[u8],
        pages: Option<&trail_session::FullPageScreenshot>,
    ) -> TrailResult<DaemonCaptureStatus> {
        let foldable = pages.is_none() && geometry.display.as_ref().is_some_and(|display| display.is_foldable());
        let hinge = if foldable { self.hinge_angle(device_id, owner).await } else { None };
        let frame = if foldable || pages.is_some() || device_id.is_instance() {
            None
        } else {
            self.frame(application.device_frames(), device_id, owner).await
        };
        let (capture_id, folder) = self.store.make_package(created_at)?;
        let mut manifest = self
            .new_manifest(
                &capture_id,
                DaemonCaptureKind::Image,
                created_at,
                device_id,
                foldable,
                application_id,
                geometry,
            )
            .await;
        manifest.image = Some(DaemonCaptureImage {
            file: DaemonCaptureImage::FILENAME.to_owned(),
            page_count: pages.map(|page| page.pages),
            page_stop: pages.map(|page| page.stop.to_owned()),
            viewport_height: pages.map(|page| page.viewport.height),
            fixed_top_height: pages.and_then(|page| page.viewport.fixed_top_height),
            fixed_bottom_height: pages.and_then(|page| page.viewport.fixed_bottom_height),
        });
        if foldable {
            manifest.fold = Some(DaemonCaptureFold { hinge_angle_degrees: hinge });
            manifest.view = self.videos().drawn_views.get(device_id).cloned();
        }
        if let Err(error) = self.write_image(&mut manifest, &folder, png, frame.as_ref()) {
            LOG.debug(
                "Image not saved; removing its package",
                &[("capture", LogValue::id(&capture_id)), ("error.type", LogValue::error_type(&error))],
            );
            remove_folder(&folder);
            return Err(error);
        }
        self.finish_image(manifest.clone(), device_id.clone(), owner.clone(), application.weak());
        Ok(DaemonCaptureStatus::new(manifest, DaemonCapturePhase::Ready, folder))
    }

    fn write_image(
        &self,
        manifest: &mut DaemonCaptureManifest,
        folder: &Path,
        png: &[u8],
        frame: Option<&DaemonCaptureFrameArt>,
    ) -> TrailResult<()> {
        let file = folder.join(DaemonCaptureImage::FILENAME);
        trail_daemon_services::write_atomically(&file, png).map_err(|error| file_failure(&error))?;
        if let Some(frame) = frame {
            manifest.frame = Some(self.store.write_frame(frame, &manifest.id)?);
        }
        self.store.write(manifest)
    }

    async fn video(
        self: &Arc<Self>,
        application: &DaemonApplication,
        device_id: &DeviceId,
        requested: Option<String>,
        sound: bool,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<DaemonCaptureStatus> {
        {
            let mut videos = self.videos();
            let conflict = || {
                TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "A video is already being recorded on the selected device.",
                )
                .detail("deviceId", device_id.as_str())
            };
            if let Some(existing) = videos.recording.get(device_id) {
                return Err(conflict().detail("captureId", existing.capture_id()));
            }
            if !videos.opening.insert(device_id.clone()) {
                return Err(conflict());
            }
        }
        let _opening = OnDrop::new(|| {
            self.videos().opening.remove(device_id);
        });
        let geometry = self.runtime.get_screen_info(device_id, owner).await?.geometry;
        let foldable = geometry.display.as_ref().is_some_and(|display| display.is_foldable());
        let application_id = match requested {
            Some(requested) => Some(requested),
            None => self.focused_application(device_id, owner).await,
        };
        let frame = if foldable || device_id.is_instance() {
            None
        } else {
            self.frame(application.device_frames(), device_id, owner).await
        };
        let created_at = SystemTime::now();
        let (capture_id, folder) = self.store.make_package(created_at)?;
        let unfinished = OnDrop::new(|| remove_folder(&folder));
        let mut manifest = self
            .new_manifest(
                &capture_id,
                DaemonCaptureKind::Video,
                created_at,
                device_id,
                foldable,
                application_id,
                geometry,
            )
            .await;
        if let Some(frame) = &frame {
            manifest.frame = Some(self.store.write_frame(frame, &capture_id)?);
        }
        let controller = DaemonVideoCaptureController::open(
            Arc::new(VideoSessions(self.runtime.clone())),
            self.store.clone(),
            owner.clone(),
            device_id.clone(),
            manifest,
            sound,
            application.stream_clock().clone(),
        )
        .await?;
        unfinished.disarm();
        self.videos().recording.insert(device_id.clone(), controller.clone());
        self.watch_termination(&controller, device_id, application.weak());
        if !device_id.is_instance() {
            self.record_speech(application, &controller, device_id);
        }
        let status = controller.status();
        self.fill_application(status.manifest.clone(), device_id.clone(), owner.clone(), controller);
        Ok(status)
    }

    /// Every video keeps what the device's screen reader says on its timeline, whenever the reader
    /// is on: the follower reads the reader's journal only on its signals, and a reader that is off
    /// says nothing.
    fn record_speech(
        &self,
        application: &DaemonApplication,
        controller: &DaemonVideoCaptureController,
        device_id: &DeviceId,
    ) {
        let Some(speech) = self.speech.get() else { return };
        let (application, device) = (application.weak(), device_id.clone());
        let read: ReadScreenReaderSpeech = Arc::new(move |mark| {
            let (application, device) = (application.clone(), device.clone());
            Box::pin(async move { read_speech(&application, &device, mark.as_ref()).await })
        });
        controller.record_speech(speech(device_id), read);
    }

    /// Follows the video through every Session it needs: it goes on in the next one where it can,
    /// and is interrupted where it cannot.
    fn watch_termination(
        self: &Arc<Self>,
        controller: &DaemonVideoCaptureController,
        device_id: &DeviceId,
        application: Weak<DaemonApplication>,
    ) {
        let (captures, controller, device_id) = (self.clone(), controller.clone(), device_id.clone());
        let capture_id = controller.capture_id().to_owned();
        // Held while the handle is stored, so the watcher cannot forget itself before that.
        let mut videos = self.videos();
        let watcher = tokio::spawn(async move {
            while let Some(termination) = controller.termination().await {
                if controller.resume(termination).await {
                    // Clients see what a video still recording lost as soon as it goes on.
                    captures.changes.notify_all();
                    continue;
                }
                captures.interrupted(&device_id, &controller, &application).await;
                return;
            }
        });
        videos.watchers.insert(capture_id, watcher.abort_handle());
    }

    async fn interrupted(
        self: &Arc<Self>,
        device_id: &DeviceId,
        controller: &DaemonVideoCaptureController,
        application: &Weak<DaemonApplication>,
    ) {
        let _writer = self.writers.track();
        {
            let mut videos = self.videos();
            videos.watchers.remove(controller.capture_id());
            let held = videos.recording.get(device_id);
            if held.is_none_or(|held| held.capture_id() != controller.capture_id()) {
                return;
            }
            videos.recording.remove(device_id);
        }
        let status = controller.stop(true).await;
        if status.manifest.video.as_ref().is_some_and(|video| !video.segments.is_empty()) {
            self.draw_preview(status.manifest, application);
        }
        self.changes.notify_all();
    }

    pub(crate) async fn stop(
        self: &Arc<Self>,
        capture_id: &str,
        application: Weak<DaemonApplication>,
    ) -> TrailResult<DaemonCaptureStatus> {
        let stopped = match self.take_recording(capture_id) {
            Some(controller) => {
                let status = controller.stop(false).await;
                self.draw_preview(status.manifest.clone(), &application);
                Ok(status)
            }
            None => self.status_of(capture_id),
        };
        self.changes.notify_all();
        stopped
    }

    /// Puts a microphone event on the timeline of a video recording the device. Synchronous, so
    /// a stop arriving right after a source change cannot close the video before the event.
    pub(crate) fn append_microphone(&self, device_id: &DeviceId, event: &MicrophoneEvent) {
        let controller = self.videos().recording.get(device_id).cloned();
        if let Some(controller) = controller {
            controller.append_microphone(event);
        }
    }

    /// Keeps a client's last 3D view of the device for its next image, and puts the views on the
    /// timeline of a video recording on it.
    pub(crate) fn append_views(&self, device_id: &DeviceId, views: &[DaemonTimedCaptureView]) -> usize {
        let Some(last) = views.iter().min_by_key(|view| view.age_nanoseconds) else { return 0 };
        let controller = {
            let mut videos = self.videos();
            videos.drawn_views.insert(device_id.clone(), last.view.clone());
            videos.recording.get(device_id).cloned()
        };
        if let Some(controller) = controller {
            controller.append(views);
        }
        views.len()
    }

    // The gallery.

    fn status_of(&self, capture_id: &str) -> TrailResult<DaemonCaptureStatus> {
        let Some(manifest) = self.store.manifest(capture_id)? else {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The Capture does not exist.")
                .detail("captureId", capture_id));
        };
        Ok(DaemonCaptureStatus::resting(manifest, self.store.folder(capture_id)))
    }

    fn referenced(&self, reference: &DaemonCaptureReference) -> TrailResult<DaemonCaptureStatus> {
        let path = match reference {
            DaemonCaptureReference::Id(capture_id) => return self.status_of(capture_id),
            DaemonCaptureReference::Path(path) => path,
        };
        let package = standardized(path);
        let is_package =
            package.extension().is_some_and(|extension| extension == DaemonCaptureFormat::PACKAGE_EXTENSION);
        if is_package
            && package.parent() == Some(standardized(&self.store.directory).as_path())
            && let Some(capture_id) = package.file_stem()
        {
            return self.status_of(&capture_id.to_string_lossy());
        }
        if !(is_package && package.is_dir()) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Not a .trailcapture package.")
                .detail("path", package.to_string_lossy()));
        }
        Ok(DaemonCaptureStatus::resting(DaemonCaptureStore::read(&package)?, package))
    }

    /// One Capture; a package in the gallery reads as the gallery's, recording or not.
    pub(crate) fn read(&self, reference: &DaemonCaptureReference) -> TrailResult<DaemonCaptureStatus> {
        let status = self.referenced(reference)?;
        if let Some(controller) = self.recording(&status.manifest.id)
            && standardized(&status.directory) == standardized(&self.store.folder(&status.manifest.id))
        {
            return Ok(controller.status());
        }
        Ok(self.exports().including_exports(&status))
    }

    /// Copies a package into the gallery, keeping its id; one the gallery already holds is not
    /// copied (the second value is false).
    pub(crate) fn import(&self, path: &Path) -> TrailResult<(DaemonCaptureStatus, bool)> {
        let imported = self.copy_in(path);
        self.changes.notify_all();
        imported
    }

    fn copy_in(&self, path: &Path) -> TrailResult<(DaemonCaptureStatus, bool)> {
        let source = self.referenced(&DaemonCaptureReference::Path(path.to_owned()))?;
        let _one_at_a_time = self.manifests.lock().unwrap_or_else(PoisonError::into_inner);
        let id = source.manifest.id.clone();
        let folder = self.store.folder(&id);
        if let Some(existing) = self.store.manifest(&id)? {
            return Ok((DaemonCaptureStatus::resting(existing, folder), false));
        }
        std::fs::create_dir_all(&self.store.directory).map_err(|error| file_failure(&error))?;
        copy_tree(&source.directory, &folder).map_err(|error| file_failure(&error))?;
        Ok((DaemonCaptureStatus::resting(source.manifest, folder), true))
    }

    /// Every Capture in the gallery, newest first, optionally one device's or one kind.
    pub(crate) fn list(
        self: &Arc<Self>,
        device_id: Option<&DeviceId>,
        kind: Option<DaemonCaptureKind>,
        application: Weak<DaemonApplication>,
    ) -> Vec<DaemonCaptureStatus> {
        let mut active: HashMap<String, DaemonCaptureStatus> =
            self.videos().recording.values().map(|video| (video.capture_id().to_owned(), video.status())).collect();
        let statuses: Vec<_> = self
            .store
            .manifests()
            .into_iter()
            .map(|manifest| {
                active.remove(&manifest.id).unwrap_or_else(|| {
                    let folder = self.store.folder(&manifest.id);
                    DaemonCaptureStatus::resting(manifest, folder)
                })
            })
            .collect();
        self.read_missing_stills(&statuses, application);
        let exports = self.exports();
        statuses
            .iter()
            .filter(|status| {
                device_id.is_none_or(|device| status.manifest.device.id.as_deref() == Some(device.as_str()))
                    && kind.is_none_or(|kind| status.manifest.kind == kind)
            })
            .map(|status| exports.including_exports(status))
            .collect()
    }

    /// Deletes Captures, their packages and exports; a video still recording is stopped first.
    pub(crate) async fn delete(&self, capture_ids: &[String]) -> Vec<String> {
        let mut deleted = Vec::new();
        for capture_id in capture_ids {
            if let Some(controller) = self.take_recording(capture_id) {
                controller.stop(false).await;
            }
            if self.exports().is_exporting(capture_id) {
                LOG.debug("Capture still exporting", &[("capture", LogValue::id(capture_id))]);
                continue;
            }
            match self.store.delete(capture_id) {
                Ok(()) => deleted.push(capture_id.clone()),
                Err(error) => LOG.debug(
                    "Capture not deleted",
                    &[("capture", LogValue::id(capture_id)), ("error.type", LogValue::error_type(&error))],
                ),
            }
        }
        self.changes.notify_all();
        deleted
    }

    // Exports.

    /// Exports a Capture beside the gallery (never into its package), named after it: an image as
    /// PNG, a video as MP4. The daemon owns an admitted render: losing the caller never cancels it.
    pub(crate) async fn export(
        self: &Arc<Self>,
        reference: &DaemonCaptureReference,
        options: DaemonCaptureExportOptions,
        export_id: Option<&str>,
    ) -> TrailResult<DaemonCaptureExport> {
        let status = self.referenced(reference)?;
        let options = options.for_capture(&status.manifest);
        let capture_id = status.manifest.id.clone();
        if self.recording(&capture_id).is_some() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The video is still recording; stop it before exporting.",
            )
            .detail("captureId", capture_id));
        }
        let job = self.exports().begin(&status, export_id)?;
        let cancel = CancellationToken::new();
        let (finished, done) = watch::channel(());
        self.export_tasks().insert(job.folder.clone(), ExportTask { cancel: cancel.clone(), done });
        let captures = self.clone();
        let task = tokio::spawn(async move {
            let rendered = tokio::select! {
                biased;
                () = cancel.cancelled() => Err(cancelled()),
                rendered = captures.render(&status, &options, &job) => rendered,
            };
            let result = match rendered {
                Ok(mut result) => {
                    result.export_id = Some(job.export_id.clone());
                    captures.exports().finish(&job, Some(result.clone()), false).map(|()| result)
                }
                Err(error) => {
                    let interrupted = error.code == TrailErrorCode::Cancelled;
                    if let Err(unrecorded) = captures.exports().finish(&job, None, interrupted) {
                        LOG.debug(
                            "Export failure could not be recorded",
                            &[
                                ("capture", LogValue::id(&job.capture_id)),
                                ("error.type", LogValue::error_type(&unrecorded)),
                            ],
                        );
                    }
                    Err(error)
                }
            };
            captures.export_tasks().remove(&job.folder);
            drop(finished);
            result
        });
        task.await.unwrap_or_else(|join| {
            LOG.error("Export task failed", &[("cause", LogValue::error(&join))]);
            Err(internal())
        })
    }

    async fn render(
        self: &Arc<Self>,
        status: &DaemonCaptureStatus,
        options: &DaemonCaptureExportOptions,
        job: &Arc<DaemonCaptureExportJob>,
    ) -> TrailResult<DaemonCaptureExport> {
        let manifest = &status.manifest;
        let time_map = match &manifest.video {
            Some(video) if options.pauses != Some(StillStretchHandling::Keep) => {
                let stretches = self.still_stretches(status).await;
                if stretches.is_none() && options.pauses.is_some() {
                    return Err(TrailError::new(
                        TrailErrorCode::CapabilityUnavailable,
                        "This computer cannot decode this video, so Trail cannot find its pauses. \
                         Export it with pauses keep.",
                    ));
                }
                let handling = options.pauses.unwrap_or(StillStretchHandling::Skip);
                DaemonStillStretches::time_map(video, stretches.as_deref(), handling)
            }
            _ => None,
        };
        let extension = if manifest.kind == DaemonCaptureKind::Image { "png" } else { "mp4" };
        let file = job.folder.join(format!("{}.{extension}", manifest.display_name()));
        let Some(codec) = &self.codec else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This daemon was started without what draws a Capture.",
            ));
        };
        if manifest.kind == DaemonCaptureKind::Video && !options.framed {
            let Some(video) = &manifest.video else {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "The video has no recorded frames to export.",
                ));
            };
            let reported = job.clone();
            return codec
                .export_plain_video(PlainVideoExport {
                    capture_id: manifest.id.clone(),
                    video: video.clone(),
                    directory: status.directory.clone(),
                    codec: options.video_codec(manifest),
                    rotate_by_held_orientation: manifest.device.platform == "ios" && manifest.device.kind == "physical",
                    // Drawn, and carried as a subtitle track, when the export asks for it.
                    captions: if options.captions { video.captions.clone().unwrap_or_default() } else { Vec::new() },
                    time_map,
                    file,
                    progress: Arc::new(move |fraction| reported.report(fraction)),
                })
                .await;
        }
        let reported = job.clone();
        DaemonCaptureMedia::new(codec.clone())
            .export(
                manifest,
                &status.directory,
                options,
                time_map,
                &file,
                Arc::new(move |fraction| reported.report(fraction)),
            )
            .await
    }

    // What is learned after a Capture returns.

    /// Rewrites a Capture's manifest at rest with `change`; the manifest as written.
    fn update(
        &self,
        capture_id: &str,
        change: impl FnOnce(&mut DaemonCaptureManifest),
    ) -> Option<DaemonCaptureManifest> {
        let _one_at_a_time = self.manifests.lock().unwrap_or_else(PoisonError::into_inner);
        let written = self.store.manifest(capture_id).and_then(|manifest| {
            let Some(mut manifest) = manifest else { return Ok(None) };
            change(&mut manifest);
            self.store.write(&manifest)?;
            Ok(Some(manifest))
        });
        match written {
            Ok(written) => {
                if written.is_some() {
                    self.changes.notify_all();
                }
                written
            }
            Err(error) => {
                LOG.debug(
                    "Capture manifest not updated",
                    &[("capture", LogValue::id(capture_id)), ("error.type", LogValue::error_type(&error))],
                );
                None
            }
        }
    }

    /// After an image returns: the app's name and version, then its preview.
    fn finish_image(
        self: &Arc<Self>,
        manifest: DaemonCaptureManifest,
        device_id: DeviceId,
        owner: SessionOwnerRequest,
        daemon: Weak<DaemonApplication>,
    ) {
        let captures = self.clone();
        let writer = self.writers.track();
        tokio::spawn(async move {
            let _writer = writer;
            let application = captures.describe_application(manifest.app.as_ref(), &device_id, &owner).await;
            let current = captures.update(&manifest.id, |current| {
                if let Some(application) = application {
                    current.app = Some(application);
                }
            });
            captures.draw_preview(current.unwrap_or(manifest), &daemon);
        });
    }

    /// While a video records: its app's name and version, kept for the manifest it will write.
    fn fill_application(
        self: &Arc<Self>,
        manifest: DaemonCaptureManifest,
        device_id: DeviceId,
        owner: SessionOwnerRequest,
        video: DaemonVideoCaptureController,
    ) {
        let captures = self.clone();
        let writer = self.writers.track();
        tokio::spawn(async move {
            let _writer = writer;
            let described = captures.describe_application(manifest.app.as_ref(), &device_id, &owner).await;
            let Some(application) = described else { return };
            let kept = application.clone();
            video.update(move |current| current.app = Some(kept));
            captures.update(&manifest.id, |current| current.app = Some(application));
        });
    }

    /// The app's name, and its version when its bundle says, as the device lists it.
    async fn describe_application(
        &self,
        application: Option<&DaemonCaptureApplication>,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> Option<DaemonCaptureApplication> {
        let application = application?;
        let installed = match self.runtime.list_applications(device_id, owner).await {
            Ok(list) => list.applications.into_iter().find(|app| app.application_id == application.id)?,
            Err(error) => {
                LOG.debug(
                    "Capture keeps no application name",
                    &[("device", LogValue::id(device_id)), ("error.type", LogValue::error_type(&error))],
                );
                return None;
            }
        };
        let info = installed.bundle_path.as_deref().and_then(|bundle| bundle_information(Path::new(bundle)));
        let text = |key: &str| {
            info.as_ref().and_then(|info| info.get(key)).and_then(plist::Value::as_string).map(str::to_owned)
        };
        Some(DaemonCaptureApplication {
            id: application.id.clone(),
            name: Some(installed.name),
            version: text("CFBundleShortVersionString"),
            build: text("CFBundleVersion"),
        })
    }

    /// Draws the Capture's preview and thumbnail after it returns and keeps them in its manifest.
    fn draw_preview(self: &Arc<Self>, manifest: DaemonCaptureManifest, application: &Weak<DaemonApplication>) {
        if self.codec.is_some()
            && let Some(permit) = admit_background_work(application)
        {
            let captures = self.clone();
            tokio::spawn(async move {
                captures.redraw_preview(&manifest, permit).await;
            });
        }
    }

    /// The preview, its thumbnail and, for a video, the card Quick Look shows.
    async fn redraw_preview(&self, manifest: &DaemonCaptureManifest, _permit: DaemonWorkPermit) {
        // A full page already is the unframed preview. It has no device shell to render.
        if manifest.image.as_ref().is_some_and(|image| image.page_count.is_some()) {
            return;
        }
        let Some(codec) = &self.codec else { return };
        let folder = self.store.folder(&manifest.id);
        let media = DaemonCaptureMedia::new(codec.clone());
        if let Some(preview) = media.draw_preview(manifest, &folder).await {
            self.update(&manifest.id, |current| current.preview = Some(preview));
        }
    }

    /// Draws again, one at a time, the previews an older daemon drew: a new look reaches every
    /// Capture already in the gallery. Videos still recording are left alone.
    pub(crate) async fn refresh_stale_previews(&self, application: &DaemonApplication) -> TrailResult<()> {
        if self.codec.is_none() {
            return Ok(());
        }
        let recording: HashSet<String> =
            self.videos().recording.values().map(|video| video.capture_id().to_owned()).collect();
        for manifest in self.store.manifests() {
            let revision = manifest.preview.as_ref().and_then(|preview| preview.revision).unwrap_or(0);
            let at_rest = manifest.kind == DaemonCaptureKind::Image
                || manifest.video.as_ref().is_some_and(|video| video.ended_at.is_some());
            if !recording.contains(&manifest.id) && revision < DaemonCaptureFormat::PREVIEW_REVISION && at_rest {
                self.redraw_preview(&manifest, application.admit_work()?).await;
            }
        }
        Ok(())
    }

    async fn focused_application(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> Option<String> {
        match self.runtime.application_context(device_id, owner).await {
            Ok(context) => {
                context.snapshot.visible_application_ids.into_iter().next().or(context.snapshot.selected_application_id)
            }
            Err(error) => {
                LOG.debug(
                    "Capture keeps no application",
                    &[("device", LogValue::id(device_id)), ("error.type", LogValue::error_type(&error))],
                );
                None
            }
        }
    }

    async fn hinge_angle(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> Option<f64> {
        match self.runtime.get_device_fold(device_id, owner).await {
            Ok(observation) => observation.state.hinge_angle_degrees,
            Err(error) => {
                LOG.debug(
                    "Capture keeps no hinge reading",
                    &[("device", LogValue::id(device_id)), ("error.type", LogValue::error_type(&error))],
                );
                None
            }
        }
    }

    /// The device's frame artwork as resolved now, with its images, to keep with a Capture.
    async fn frame(
        &self,
        frames: &DaemonDeviceFrameStore,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> Option<DaemonCaptureFrameArt> {
        let art = async {
            let manifest = self.runtime.resolve_device_frame(device_id, owner, frames).await?.manifest;
            let mut layers = Vec::with_capacity(manifest.layers.len());
            for layer in &manifest.layers {
                let asset = frames.read_asset(device_id, &manifest.revision, &layer.sha256)?;
                layers.push(DaemonCaptureFrameArtLayer {
                    role: layer.role,
                    mask_polarity: layer.mask_polarity,
                    source_rect: layer.source_rect,
                    destination_rect: layer.destination_rect,
                    png: asset.data,
                });
            }
            TrailResult::Ok(DaemonCaptureFrameArt {
                frame_size: manifest.frame_size,
                display_rect: manifest.display_rect,
                corner_radii: manifest.corner_radii,
                content_rotation: manifest.screen_geometry.display.map_or(0, |display| display.content_rotation),
                layers,
            })
        };
        art.await
            .inspect_err(|error| {
                LOG.debug(
                    "Capture keeps no device frame",
                    &[("device", LogValue::id(device_id)), ("error.type", LogValue::error_type(error))],
                );
            })
            .ok()
    }

    // Still stretches.

    /// The still stretches of a stopped video: its manifest's, else read from its files (and kept
    /// in the manifest when the Capture is the gallery's). A read already running for it is joined.
    async fn still_stretches(&self, status: &DaemonCaptureStatus) -> Option<Vec<ScreenVideoStretch>> {
        let video = status.manifest.video.as_ref().filter(|video| video.duration_nanoseconds.is_some())?;
        if let Some(known) = &video.still_stretches {
            return Some(known.clone());
        }
        let capture_id = status.manifest.id.clone();
        let read = still_read(self.codec.clone(), video.clone(), status.directory.clone(), capture_id.clone());
        if standardized(&status.directory) != standardized(&self.store.folder(&capture_id)) {
            return read.await;
        }
        let (running, started) = {
            let mut stills = self.stills();
            match stills.reads.get(&capture_id) {
                Some(running) => (running.clone(), false),
                None => {
                    let task = tokio::spawn(read);
                    let shared = task.map(|read| read.ok().flatten()).boxed().shared();
                    stills.reads.insert(capture_id.clone(), shared.clone());
                    (shared, true)
                }
            }
        };
        let found = running.await;
        if started {
            self.stills().reads.remove(&capture_id);
            match &found {
                Some(found) => {
                    self.update(&capture_id, |manifest| {
                        if let Some(video) = &mut manifest.video {
                            video.still_stretches = Some(found.clone());
                        }
                    });
                }
                // Not read again on every listing; an export still tries.
                None => {
                    self.stills().failures.insert(capture_id);
                }
            }
        }
        found
    }

    /// Reads, one after another in the background, the still stretches of the gallery's stopped
    /// videos that have none yet, so their preview can show the edit.
    fn read_missing_stills(self: &Arc<Self>, statuses: &[DaemonCaptureStatus], application: Weak<DaemonApplication>) {
        let mut stills = self.stills();
        let missing: Vec<_> =
            statuses
                .iter()
                .filter(|status| {
                    let id = &status.manifest.id;
                    status.phase != DaemonCapturePhase::Recording
                        && status.manifest.kind == DaemonCaptureKind::Video
                        && status.manifest.video.as_ref().is_some_and(|video| {
                            video.duration_nanoseconds.is_some() && video.still_stretches.is_none()
                        })
                        && !stills.reads.contains_key(id)
                        && !stills.backlog.contains(id)
                        && !stills.failures.contains(id)
                })
                .cloned()
                .collect();
        if missing.is_empty() {
            return;
        }
        let queue = stills.queue.get_or_insert_with(|| background_reader(Arc::downgrade(self), application)).clone();
        for status in missing {
            stills.backlog.insert(status.manifest.id.clone());
            if queue.send(status).is_err() {
                LOG.debug("The still stretch reader is gone", &[]);
            }
        }
    }
}

#[async_trait]
impl DaemonFeature for Captures {
    fn blocks_retirement(&self) -> bool {
        let recording = !self.videos().recording.is_empty();
        recording || self.writers.is_active() || !self.export_tasks().is_empty()
    }

    async fn release_device(&self, transition: &DeviceTransition) {
        let _writer = self.writers.track();
        let video = {
            let mut videos = self.videos();
            videos.drawn_views.remove(&transition.device_id);
            let video = videos.recording.remove(&transition.device_id);
            if let Some(video) = &video
                && let Some(watcher) = videos.watchers.remove(video.capture_id())
            {
                watcher.abort();
            }
            video
        };
        if let Some(video) = video {
            video.stop(false).await;
            self.changes.notify_all();
        }
    }

    /// A video stopped at shutdown keeps its files whole, and an admitted export gets to close its
    /// writers and record the interruption before the gallery is let go.
    async fn shutdown(&self) {
        let videos: Vec<_> = {
            let mut videos = self.videos();
            for (_, watcher) in videos.watchers.drain() {
                watcher.abort();
            }
            videos.recording.drain().map(|(_, video)| video).collect()
        };
        let exports: Vec<_> = self
            .export_tasks()
            .values()
            .map(|task| {
                task.cancel.cancel();
                task.done.clone()
            })
            .collect();
        tokio::join!(
            join_all(videos.iter().map(|video| video.stop(false))),
            join_all(exports.into_iter().map(|mut done| async move { while done.changed().await.is_ok() {} })),
        );
    }
}

/// A queued maintenance item may wait across requests. Only a running item keeps the daemon busy.
fn admit_background_work(application: &Weak<DaemonApplication>) -> Option<DaemonWorkPermit> {
    let application = application.upgrade()?;
    match application.admit_work() {
        Ok(permit) => Some(permit),
        Err(error) => {
            LOG.debug("Capture maintenance stopped", &[("error.code", LogValue::public(error.code))]);
            None
        }
    }
}

fn background_reader(
    captures: Weak<Captures>,
    application: Weak<DaemonApplication>,
) -> mpsc::UnboundedSender<DaemonCaptureStatus> {
    let (sender, mut queue) = mpsc::unbounded_channel::<DaemonCaptureStatus>();
    tokio::spawn(async move {
        while let Some(status) = queue.recv().await {
            let Some(captures) = captures.upgrade() else { return };
            let Some(_permit) = admit_background_work(&application) else { return };
            captures.still_stretches(&status).await;
            captures.stills().backlog.remove(&status.manifest.id);
        }
    });
    sender
}

fn still_read(
    codec: Option<Arc<dyn CaptureMediaCodec>>,
    video: trail_daemon_services::DaemonCaptureVideo,
    directory: PathBuf,
    capture_id: String,
) -> BoxFuture<'static, Option<Vec<ScreenVideoStretch>>> {
    Box::pin(async move { DaemonStillStretches::read(codec?, &video, &directory, &capture_id).await })
}

async fn read_speech(
    application: &Weak<DaemonApplication>,
    device_id: &DeviceId,
    mark: Option<&trail_tools::ScreenReaderSpeechMark>,
) -> TrailResult<trail_tools::ScreenReaderSpeechResult> {
    let application = application.upgrade().ok_or_else(cancelled)?;
    let owner = SessionOwnerRequest::new(
        SessionClientKind::Daemon,
        OBSERVER_CLIENT_INSTANCE_ID,
        "tools.screenReader.speech.read",
        "observation-tools.screenReader.speech.read",
        None,
    )?;
    application.screen_reader_speech(device_id, mark, &owner).await
}

/// The device's system as people read it: CoreSimulator's
/// `com.apple.CoreSimulator.SimRuntime.iOS-27-2` becomes `iOS 27.2`; other names stay.
fn operating_system(runtime: &str) -> String {
    let Some(rest) = runtime.strip_prefix("com.apple.CoreSimulator.SimRuntime.") else { return runtime.to_owned() };
    // `iOS-27-2-iPhone19-4`: the system, then its version up to the first non-number.
    let mut parts = rest.split('-').filter(|part| !part.is_empty());
    let Some(name) = parts.next() else { return runtime.to_owned() };
    let version: Vec<&str> = parts.take_while(|part| part.chars().all(char::is_numeric)).collect();
    if version.is_empty() { name.to_owned() } else { format!("{name} {}", version.join(".")) }
}

fn bundle_information(bundle: &Path) -> Option<plist::Dictionary> {
    let file = bundle.join("Info.plist");
    match plist::Value::from_file(&file) {
        Ok(value) => value.into_dictionary(),
        Err(error) => {
            LOG.debug("Capture keeps no application version", &[("cause", LogValue::error(&error))]);
            None
        }
    }
}

/// `path` without `.` and `..`, by its text alone.
fn standardized(path: &Path) -> PathBuf {
    let mut standardized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                standardized.pop();
            }
            other => standardized.push(other),
        }
    }
    standardized
}

/// Copies a package's folders and files. A link inside it is left out: it could name anything on
/// this host.
fn copy_tree(source: &Path, destination: &Path) -> io::Result<()> {
    std::fs::create_dir(destination)?;
    for entry in std::fs::read_dir(source)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        let target = destination.join(entry.file_name());
        if kind.is_dir() {
            copy_tree(&entry.path(), &target)?;
        } else if kind.is_file() {
            std::fs::copy(entry.path(), target)?;
        } else {
            LOG.debug("A link in a Capture package was not copied", &[]);
        }
    }
    Ok(())
}

fn remove_folder(folder: &Path) {
    if let Err(error) = std::fs::remove_dir_all(folder) {
        LOG.debug("Unfinished Capture package left", &[("cause", LogValue::error(&error))]);
    }
}

fn cancelled() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The daemon operation was cancelled.")
}

fn internal() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The daemon could not complete the operation.")
        .cause(TrailErrorCode::Internal)
}

fn file_failure(error: &io::Error) -> TrailError {
    LOG.debug("Capture files could not be written", &[("cause", LogValue::error(error))]);
    internal()
}

fn scan_busy() -> TrailError {
    TrailError::new(TrailErrorCode::ClaimConflict, "A full-page screenshot is in progress on this device.")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_simulator_runtime_reads_as_its_system_and_version() {
        assert_eq!(operating_system("com.apple.CoreSimulator.SimRuntime.iOS-27-2"), "iOS 27.2");
        assert_eq!(operating_system("com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4"), "iOS 27.2");
        assert_eq!(operating_system("Android 16"), "Android 16");
    }
}
