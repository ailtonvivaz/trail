use std::path::PathBuf;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use trail_base::{Buffering, ChangeSignal, EventStream, event_stream};
use trail_logging::LogValue;

use crate::LOG;
use crate::camera_frame_arena::CameraFrameArena;
use crate::camera_frame_composer::{CameraFrameComposer, CameraFrameFit, CameraPixelGeometry, ComposedCameraFrame};
use crate::camera_runtime_error::IosCameraRuntimeError;
use crate::native::image::{CameraImage, CameraImageContext};
use crate::native::video::VideoReader;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CameraProducerHealth {
    Idle,
    Running { last_frame_at: Option<Instant> },
    Failed(String),
}

/// What feeds the frame arena from one source.
#[async_trait]
pub trait CameraFrameProducing: Send + Sync {
    async fn prepare(&self) -> Result<(), IosCameraRuntimeError>;
    async fn start(&self) -> Result<(), IosCameraRuntimeError>;
    async fn stop(&self);
    fn health(&self) -> CameraProducerHealth;

    /// Signals each time [`health`](Self::health) may have changed on its own, outside `start` and
    /// `stop` (a failure, a recovery, a source that went away), until the stream is dropped. A
    /// signal carries no value: the observer reads `health` again.
    ///
    /// A producer whose health changes only with its lifecycle calls (a still image) has nothing to
    /// signal, so the stream ends at once.
    fn health_changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        sender.finish();
        stream
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Runs picture work off the async threads.
async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, IosCameraRuntimeError> + Send + 'static,
) -> Result<T, IosCameraRuntimeError> {
    match tokio::task::spawn_blocking(work).await {
        Ok(result) => result,
        Err(error) => Err(IosCameraRuntimeError::ProducerFailed(error.to_string())),
    }
}

pub struct CameraImageProducer {
    file_path: PathBuf,
    fit: CameraFrameFit,
    mirror: bool,
    geometry: CameraPixelGeometry,
    arena: Arc<CameraFrameArena>,
    prepared: Mutex<Option<Arc<ComposedCameraFrame>>>,
    state: Mutex<CameraProducerHealth>,
}

impl CameraImageProducer {
    pub fn new(
        file_path: PathBuf,
        fit: CameraFrameFit,
        mirror: bool,
        geometry: CameraPixelGeometry,
        arena: Arc<CameraFrameArena>,
    ) -> Self {
        Self {
            file_path,
            fit,
            mirror,
            geometry,
            arena,
            prepared: Mutex::new(None),
            state: Mutex::new(CameraProducerHealth::Idle),
        }
    }
}

#[async_trait]
impl CameraFrameProducing for CameraImageProducer {
    async fn prepare(&self) -> Result<(), IosCameraRuntimeError> {
        let (path, fit, mirror, geometry) = (self.file_path.clone(), self.fit, self.mirror, self.geometry);
        let frame = blocking(move || {
            let image = CameraFrameComposer::load_image(&path)?;
            Ok(CameraFrameComposer::compose(&image, geometry, fit, mirror)?)
        })
        .await?;
        *lock(&self.prepared) = Some(Arc::new(frame));
        Ok(())
    }

    async fn start(&self) -> Result<(), IosCameraRuntimeError> {
        if lock(&self.prepared).is_none() {
            self.prepare().await?;
        }
        let Some(frame) = lock(&self.prepared).clone() else {
            return Err(IosCameraRuntimeError::ProducerFailed("Image producer was not prepared".to_owned()));
        };
        self.arena.publish(
            CameraFrameComposer::dimension(frame.width),
            CameraFrameComposer::dimension(frame.height),
            &frame.bgra,
        )?;
        *lock(&self.state) = CameraProducerHealth::Running { last_frame_at: Some(Instant::now()) };
        Ok(())
    }

    async fn stop(&self) {
        *lock(&self.state) = CameraProducerHealth::Idle;
    }

    fn health(&self) -> CameraProducerHealth {
        lock(&self.state).clone()
    }
}

/// What a video's decode thread shares with its producer.
struct Pump {
    file_path: PathBuf,
    fit: CameraFrameFit,
    mirror: bool,
    geometry: CameraPixelGeometry,
    arena: Arc<CameraFrameArena>,
    state: Arc<Mutex<CameraProducerHealth>>,
    /// The pump fails on its own (the file went away, a decode error).
    health_signal: ChangeSignal<()>,
    stop: Arc<StopSignal>,
}

#[derive(Default)]
struct StopSignal {
    stopped: Mutex<bool>,
    changed: Condvar,
}

impl StopSignal {
    fn stop(&self) {
        *lock(&self.stopped) = true;
        self.changed.notify_all();
    }

    fn is_stopped(&self) -> bool {
        *lock(&self.stopped)
    }

    /// Waits for `deadline`; returns early, with `true`, when stopped.
    fn wait_until(&self, deadline: Instant) -> bool {
        let mut stopped = lock(&self.stopped);
        loop {
            let now = Instant::now();
            if *stopped || now >= deadline {
                return *stopped;
            }
            stopped = self.changed.wait_timeout(stopped, deadline - now).unwrap_or_else(PoisonError::into_inner).0;
        }
    }
}

impl Pump {
    fn run(self) {
        let context = CameraImageContext::new();
        while !self.stop.is_stopped() {
            // A successful end of file reopens the asset: the video loops.
            if let Err(error) = self.play_once(&context) {
                if !self.stop.is_stopped() {
                    *lock(&self.state) = CameraProducerHealth::Failed(error.to_string());
                    self.health_signal.notify_all();
                }
                return;
            }
        }
    }

    fn play_once(&self, context: &CameraImageContext) -> Result<(), IosCameraRuntimeError> {
        let mut reader = VideoReader::open(&self.file_path)?;
        let wall_start = Instant::now();
        let mut first_presentation = None;
        while !self.stop.is_stopped() {
            let Some(sample) = reader.next_sample() else { break };
            if sample.presentation_seconds.is_finite() {
                let first = *first_presentation.get_or_insert(sample.presentation_seconds);
                let elapsed = (sample.presentation_seconds - first).max(0.0);
                let target = Duration::try_from_secs_f64(elapsed).ok().and_then(|at| wall_start.checked_add(at));
                if target.is_some_and(|target| self.stop.wait_until(target)) {
                    return Ok(());
                }
            }
            let Some(buffer) = sample.pixel_buffer else { continue };
            let Some(image) = CameraImage::from_pixel_buffer(context, &buffer) else { continue };
            let frame = CameraFrameComposer::compose(&image, self.geometry, self.fit, self.mirror)?;
            self.arena.publish(
                CameraFrameComposer::dimension(frame.width),
                CameraFrameComposer::dimension(frame.height),
                &frame.bgra,
            )?;
            *lock(&self.state) = CameraProducerHealth::Running { last_frame_at: Some(Instant::now()) };
        }
        match reader.failure() {
            Some(message) if !self.stop.is_stopped() => Err(IosCameraRuntimeError::ProducerFailed(message)),
            _ => Ok(()),
        }
    }
}

struct RunningPump {
    stop: Arc<StopSignal>,
    thread: JoinHandle<()>,
}

pub struct CameraVideoProducer {
    file_path: PathBuf,
    fit: CameraFrameFit,
    mirror: bool,
    geometry: CameraPixelGeometry,
    arena: Arc<CameraFrameArena>,
    pump: Mutex<Option<RunningPump>>,
    state: Arc<Mutex<CameraProducerHealth>>,
    prepared: Mutex<bool>,
    health_signal: ChangeSignal<()>,
}

impl CameraVideoProducer {
    pub fn new(
        file_path: PathBuf,
        fit: CameraFrameFit,
        mirror: bool,
        geometry: CameraPixelGeometry,
        arena: Arc<CameraFrameArena>,
    ) -> Self {
        Self {
            file_path,
            fit,
            mirror,
            geometry,
            arena,
            pump: Mutex::new(None),
            state: Arc::new(Mutex::new(CameraProducerHealth::Idle)),
            prepared: Mutex::new(false),
            health_signal: ChangeSignal::new(),
        }
    }
}

#[async_trait]
impl CameraFrameProducing for CameraVideoProducer {
    async fn prepare(&self) -> Result<(), IosCameraRuntimeError> {
        let path = self.file_path.clone();
        blocking(move || {
            if !crate::native::video::has_video_track(&path) {
                return Err(IosCameraRuntimeError::InvalidSource(format!("No video track in {}", path.display())));
            }
            Ok(())
        })
        .await?;
        *lock(&self.prepared) = true;
        Ok(())
    }

    async fn start(&self) -> Result<(), IosCameraRuntimeError> {
        // A pump that ended on a failure left its handle behind.
        if lock(&self.pump).as_ref().is_some_and(|running| !running.thread.is_finished()) {
            return Ok(());
        }
        if !*lock(&self.prepared) {
            self.prepare().await?;
        }
        let stop = Arc::new(StopSignal::default());
        let pump = Pump {
            file_path: self.file_path.clone(),
            fit: self.fit,
            mirror: self.mirror,
            geometry: self.geometry,
            arena: self.arena.clone(),
            state: self.state.clone(),
            health_signal: self.health_signal.clone(),
            stop: stop.clone(),
        };
        let mut slot = lock(&self.pump);
        *lock(&self.state) = CameraProducerHealth::Running { last_frame_at: None };
        let thread = std::thread::Builder::new()
            .name("trail-camera-video".to_owned())
            .spawn(move || pump.run())
            .map_err(|error| IosCameraRuntimeError::ProducerFailed(error.to_string()))?;
        *slot = Some(RunningPump { stop, thread });
        Ok(())
    }

    async fn stop(&self) {
        let running = lock(&self.pump).take();
        if let Some(running) = running {
            running.stop.stop();
            let joined = tokio::task::spawn_blocking(move || running.thread.join().is_ok()).await;
            if !matches!(joined, Ok(true)) {
                LOG.debug("The camera video thread did not end cleanly", &[("source", LogValue::public("video"))]);
            }
        }
        *lock(&self.state) = CameraProducerHealth::Idle;
    }

    fn health(&self) -> CameraProducerHealth {
        lock(&self.state).clone()
    }

    fn health_changes(&self) -> EventStream<()> {
        self.health_signal.changes(None)
    }
}

impl Drop for CameraVideoProducer {
    fn drop(&mut self) {
        if let Some(running) = lock(&self.pump).take() {
            running.stop.stop();
        }
    }
}
