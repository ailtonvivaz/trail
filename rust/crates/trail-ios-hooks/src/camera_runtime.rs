use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{ChangeSignal, EventStream, OnDrop, OwnedTask, run_to_completion};
use trail_tools::{CameraFrameCode, CameraPreviewFrame, CameraPreviewRequest};
use uuid::Uuid;

use crate::camera_frame_arena::CameraFrameArena;
use crate::camera_frame_composer::CameraPixelGeometry;
use crate::camera_frame_inspector::CameraFrameInspector;
use crate::camera_frame_producer::{
    CameraFrameProducing, CameraImageProducer, CameraProducerHealth, CameraVideoProducer,
};
use crate::camera_runtime_error::IosCameraRuntimeError;
use crate::camera_runtime_source::IosCameraRuntimeSource;
use crate::camera_webcam_producer::CameraWebcamProducer;

type Producer = Arc<dyn CameraFrameProducing>;

pub type CameraProducerFactory = Arc<
    dyn Fn(
            &IosCameraRuntimeSource,
            CameraPixelGeometry,
            Arc<CameraFrameArena>,
        ) -> Result<Producer, IosCameraRuntimeError>
        + Send
        + Sync,
>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosCameraRuntimePhase {
    Off,
    Prepared,
    Standby,
    Running,
    Released,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosCameraRuntimeSnapshot {
    pub phase: IosCameraRuntimePhase,
    pub source: Option<IosCameraRuntimeSource>,
    pub generation: u64,
    pub diagnostic: Option<String>,
    pub health: CameraProducerHealth,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosCameraRuntimePreparation {
    pub id: Uuid,
    pub base_generation: u64,
}

#[derive(Clone)]
struct Entry {
    source: IosCameraRuntimeSource,
    producer: Producer,
    geometry: CameraPixelGeometry,
    arena: Arc<CameraFrameArena>,
}

/// The relay of the active producer's health signal into this runtime's own.
struct ProducerWatch {
    producer: Producer,
    _relay: OwnedTask<()>,
}

struct State {
    generation: u64,
    phase: IosCameraRuntimePhase,
    active: Option<Entry>,
    prepared: HashMap<Uuid, (u64, Entry)>,
    diagnostic: Option<String>,
    producer_watch: Option<ProducerWatch>,
}

struct Inner {
    state: Mutex<State>,
    /// Serializes lifecycle mutations; health snapshots still proceed.
    mutation: tokio::sync::Mutex<()>,
    factory: CameraProducerFactory,
    health_signal: ChangeSignal<()>,
}

/// Owns the one host-side producer allowed for an iOS Simulator device.
///
/// Replacing the source is split into prepare and commit. Preparation validates and allocates the
/// candidate without touching the active producer. Commit stops the old producer, starts the
/// candidate and restores the previous one when the candidate fails. A failed restore is terminal
/// and reports both failures.
#[derive(Clone)]
pub struct IosSimulatorCameraRuntime {
    inner: Arc<Inner>,
}

impl Default for IosSimulatorCameraRuntime {
    fn default() -> Self {
        Self::new(Arc::new(make_producer))
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn snapshot(&self) -> IosCameraRuntimeSnapshot {
        let state = self.state();
        IosCameraRuntimeSnapshot {
            phase: state.phase,
            source: state.active.as_ref().map(|entry| entry.source.clone()),
            generation: state.generation,
            diagnostic: state.diagnostic.clone(),
            health: state.active.as_ref().map_or(CameraProducerHealth::Idle, |entry| entry.producer.health()),
        }
    }

    /// Relays the active producer's health signal, and only its: a replaced or cleared producer's
    /// relay is cancelled, so a late failure of a stopped producer never reaches an observer.
    fn watch_active_producer(&self) {
        let mut state = self.state();
        let current = state.active.as_ref().map(|entry| entry.producer.clone());
        if let (Some(watch), Some(current)) = (&state.producer_watch, &current)
            && Arc::ptr_eq(&watch.producer, current)
        {
            return;
        }
        state.producer_watch = current.map(|producer| {
            let mut changes = producer.health_changes();
            let signal = self.health_signal.clone();
            let relay = OwnedTask::spawn(async move {
                while changes.next().await.is_some() {
                    signal.notify_all();
                }
            });
            ProducerWatch { producer, _relay: relay }
        });
    }

    async fn discard_prepared_before_current_generation(&self) {
        let stale: Vec<Producer> = {
            let mut state = self.state();
            let generation = state.generation;
            let ids: Vec<Uuid> =
                state.prepared.iter().filter(|(_, (base, _))| *base != generation).map(|(id, _)| *id).collect();
            ids.iter().filter_map(|id| state.prepared.remove(id)).map(|(_, entry)| entry.producer).collect()
        };
        for producer in stale {
            producer.stop().await;
        }
    }

    async fn commit(
        &self,
        token: IosCameraRuntimePreparation,
        start_immediately: bool,
        cancelled: &AtomicBool,
    ) -> Result<IosCameraRuntimeSnapshot, IosCameraRuntimeError> {
        let _mutation = self.mutation.lock().await;
        let (base, candidate, actual, previous, previous_phase) = {
            let mut state = self.state();
            let Some((base, candidate)) = state.prepared.remove(&token.id) else {
                return Err(IosCameraRuntimeError::UnknownPreparation(token.id));
            };
            (base, candidate, state.generation, state.active.clone(), state.phase)
        };
        if base != actual || token.base_generation != base {
            candidate.producer.stop().await;
            return Err(IosCameraRuntimeError::StalePreparation {
                expected_generation: base,
                actual_generation: actual,
            });
        }

        if let Some(previous) = &previous {
            previous.producer.stop().await;
        }
        let should_start = start_immediately || candidate.source.is_static();
        let check = || {
            if cancelled.load(Ordering::SeqCst) { Err(IosCameraRuntimeError::Cancelled) } else { Ok(()) }
        };
        let started = async {
            check()?;
            if should_start {
                candidate.producer.start().await?;
            }
            check()
        }
        .await;

        let Err(error) = started else {
            {
                let mut state = self.state();
                state.active = Some(candidate);
                state.generation = next_generation(state.generation);
                state.phase =
                    if should_start { IosCameraRuntimePhase::Running } else { IosCameraRuntimePhase::Standby };
                state.diagnostic = None;
            }
            self.watch_active_producer();
            self.discard_prepared_before_current_generation().await;
            return Ok(self.snapshot());
        };

        candidate.producer.stop().await;
        let mut rollback_failure = None;
        if let Some(previous) = previous {
            if previous_phase == IosCameraRuntimePhase::Standby && !previous.source.is_static() {
                self.state().phase = IosCameraRuntimePhase::Standby;
                self.watch_active_producer();
            } else {
                match previous.producer.start().await {
                    Ok(()) => {
                        self.state().phase = IosCameraRuntimePhase::Running;
                        self.watch_active_producer();
                    }
                    Err(failure) => rollback_failure = Some(failure),
                }
            }
        } else {
            let mut state = self.state();
            state.active = None;
            state.phase = IosCameraRuntimePhase::Off;
        }

        let Some(rollback) = rollback_failure else {
            self.state().diagnostic = Some(format!("Camera source replacement failed and was rolled back: {error}"));
            return Err(error);
        };
        self.state().active = None;
        self.watch_active_producer();
        {
            let mut state = self.state();
            state.generation = next_generation(state.generation);
            state.phase = IosCameraRuntimePhase::Failed;
            state.diagnostic = Some(format!("Camera source replacement failed: {error}; rollback failed: {rollback}"));
        }
        Err(IosCameraRuntimeError::RollbackFailed { operation: error.to_string(), rollback: rollback.to_string() })
    }

    fn active_producer(&self) -> Option<(Producer, bool)> {
        self.state().active.as_ref().map(|entry| (entry.producer.clone(), entry.source.is_static()))
    }
}

impl IosSimulatorCameraRuntime {
    pub fn new(factory: CameraProducerFactory) -> Self {
        Self {
            inner: Arc::new(Inner {
                state: Mutex::new(State {
                    generation: 0,
                    phase: IosCameraRuntimePhase::Off,
                    active: None,
                    prepared: HashMap::new(),
                    diagnostic: None,
                    producer_watch: None,
                }),
                mutation: tokio::sync::Mutex::new(()),
                factory,
                health_signal: ChangeSignal::new(),
            }),
        }
    }

    /// Validates a source and allocates its producer without stopping or replacing the active one.
    pub async fn prepare(
        &self,
        source: IosCameraRuntimeSource,
        geometry: CameraPixelGeometry,
        frame_path: impl Into<std::path::PathBuf>,
    ) -> Result<IosCameraRuntimePreparation, IosCameraRuntimeError> {
        let inner = &self.inner;
        let base_generation = inner.state().generation;
        let arena = Arc::new(CameraFrameArena::new(frame_path));
        let candidate = (inner.factory)(&source, geometry, arena.clone())?;
        if let Err(error) = candidate.prepare().await {
            candidate.stop().await;
            return Err(error);
        }
        let token = {
            let mut state = inner.state();
            if base_generation == state.generation {
                let token = IosCameraRuntimePreparation { id: Uuid::new_v4(), base_generation };
                let entry = Entry { source, producer: candidate.clone(), geometry, arena };
                state.prepared.insert(token.id, (base_generation, entry));
                if state.active.is_none() {
                    state.phase = IosCameraRuntimePhase::Prepared;
                }
                state.diagnostic = None;
                Ok(token)
            } else {
                Err(IosCameraRuntimeError::StalePreparation {
                    expected_generation: base_generation,
                    actual_generation: state.generation,
                })
            }
        };
        if token.is_err() {
            candidate.stop().await;
        }
        token
    }

    /// Atomically replaces the active producer. Only a token prepared against the current
    /// generation commits. Without `start_immediately` a live source (webcam, video) is armed in
    /// standby, with no host capture until the app opens the camera.
    ///
    /// Dropping the future rolls the replacement back.
    pub async fn commit(
        &self,
        token: IosCameraRuntimePreparation,
        start_immediately: bool,
    ) -> Result<IosCameraRuntimeSnapshot, IosCameraRuntimeError> {
        let cancelled = Arc::new(AtomicBool::new(false));
        let flag = cancelled.clone();
        let abandoned = OnDrop::new(move || flag.store(true, Ordering::SeqCst));
        let runtime = self.clone();
        let result =
            run_to_completion(async move { runtime.commit_unless(token, start_immediately, &cancelled).await }).await;
        abandoned.disarm();
        result
    }

    /// [`commit`](Self::commit) for a caller that already runs to completion and says through
    /// `cancelled` that nobody waits any more.
    pub(crate) async fn commit_unless(
        &self,
        token: IosCameraRuntimePreparation,
        start_immediately: bool,
        cancelled: &AtomicBool,
    ) -> Result<IosCameraRuntimeSnapshot, IosCameraRuntimeError> {
        self.inner.commit(token, start_immediately, cancelled).await
    }

    /// Starts or stops a retained live producer to match whether the target app has an open capture
    /// session. Still images stay published in the arena.
    pub async fn set_capture_demanded(&self, demanded: bool) -> IosCameraRuntimeSnapshot {
        let inner = self.inner.clone();
        run_to_completion(async move {
            let _mutation = inner.mutation.lock().await;
            let Some((producer, false)) = inner.active_producer() else { return inner.snapshot() };
            let phase = inner.state().phase;
            if demanded && phase == IosCameraRuntimePhase::Standby {
                match producer.start().await {
                    Ok(()) => {
                        let mut state = inner.state();
                        state.phase = IosCameraRuntimePhase::Running;
                        state.diagnostic = None;
                    }
                    Err(error) => {
                        producer.stop().await;
                        {
                            let mut state = inner.state();
                            state.phase = IosCameraRuntimePhase::Failed;
                            state.diagnostic = Some(error.to_string());
                        }
                        inner.health_signal.notify_all();
                    }
                }
            } else if !demanded && phase == IosCameraRuntimePhase::Running {
                producer.stop().await;
                let mut state = inner.state();
                state.phase = IosCameraRuntimePhase::Standby;
                state.diagnostic = None;
            }
            inner.snapshot()
        })
        .await
    }

    /// Discards a prepared candidate. Idempotent, so cancellation and caller cleanup converge.
    pub async fn rollback(&self, token: IosCameraRuntimePreparation) {
        let inner = self.inner.clone();
        run_to_completion(async move {
            let _mutation = inner.mutation.lock().await;
            let candidate = inner.state().prepared.remove(&token.id);
            let Some((_, candidate)) = candidate else { return };
            candidate.producer.stop().await;
            let mut state = inner.state();
            if state.active.is_none() && state.prepared.is_empty() {
                state.phase = IosCameraRuntimePhase::Off;
            }
        })
        .await;
    }

    /// Stops live work and keeps the source for a later restart.
    pub async fn release(&self) -> IosCameraRuntimeSnapshot {
        let inner = self.inner.clone();
        run_to_completion(async move {
            let _mutation = inner.mutation.lock().await;
            let active = inner.active_producer();
            if let Some((producer, _)) = &active {
                producer.stop().await;
            }
            {
                let mut state = inner.state();
                state.phase =
                    if active.is_none() { IosCameraRuntimePhase::Off } else { IosCameraRuntimePhase::Released };
                state.diagnostic = None;
            }
            inner.snapshot()
        })
        .await
    }

    /// Restarts only the retained producer; the hook configuration is left as it is.
    pub async fn restart(&self) -> Result<IosCameraRuntimeSnapshot, IosCameraRuntimeError> {
        let inner = self.inner.clone();
        run_to_completion(async move {
            let _mutation = inner.mutation.lock().await;
            let Some((producer, _)) = inner.active_producer() else { return Ok(inner.snapshot()) };
            producer.stop().await;
            let restarted = match producer.prepare().await {
                Ok(()) => producer.start().await,
                Err(error) => Err(error),
            };
            let mut state = inner.state();
            match restarted {
                Ok(()) => {
                    state.phase = IosCameraRuntimePhase::Running;
                    state.diagnostic = None;
                    drop(state);
                    Ok(inner.snapshot())
                }
                Err(error) => {
                    state.phase = IosCameraRuntimePhase::Failed;
                    state.diagnostic = Some(error.to_string());
                    Err(error)
                }
            }
        })
        .await
    }

    /// Stops every candidate and forgets the source. Repeated calls are safe.
    pub async fn clear(&self) -> IosCameraRuntimeSnapshot {
        let inner = self.inner.clone();
        run_to_completion(async move {
            let _mutation = inner.mutation.lock().await;
            let (changed, pending, active) = {
                let mut state = inner.state();
                let changed =
                    state.active.is_some() || !state.prepared.is_empty() || state.phase != IosCameraRuntimePhase::Off;
                let pending: Vec<Producer> = state.prepared.drain().map(|(_, (_, entry))| entry.producer).collect();
                (changed, pending, state.active.as_ref().map(|entry| entry.producer.clone()))
            };
            for producer in pending.iter().chain(active.iter()) {
                producer.stop().await;
            }
            inner.state().active = None;
            inner.watch_active_producer();
            {
                let mut state = inner.state();
                if changed {
                    state.generation = next_generation(state.generation);
                }
                state.phase = IosCameraRuntimePhase::Off;
                state.diagnostic = None;
            }
            inner.snapshot()
        })
        .await
    }

    pub fn health(&self) -> IosCameraRuntimeSnapshot {
        self.inner.snapshot()
    }

    /// Signals each time the active producer's health may have changed on its own (it failed,
    /// recovered or lost its source) until the stream is dropped. Lifecycle calls on this runtime
    /// do not signal: their callers report what they did. A signal carries no value.
    pub fn health_changes(&self) -> EventStream<()> {
        self.inner.health_signal.changes(None)
    }

    /// Signals the health observers without a producer change: something outside the producer that
    /// the reported state depends on changed (the app process that carried the hook exited).
    pub fn signal_external_change(&self) {
        self.inner.health_signal.notify_all();
    }

    fn active_frame_source(&self) -> Option<(Arc<CameraFrameArena>, CameraPixelGeometry)> {
        self.inner.state().active.as_ref().map(|entry| (entry.arena.clone(), entry.geometry))
    }

    /// A still of the arena of the active producer; `None` without a source or a published frame.
    pub async fn preview(
        &self,
        request: CameraPreviewRequest,
    ) -> Result<Option<CameraPreviewFrame>, IosCameraRuntimeError> {
        let Some((arena, geometry)) = self.active_frame_source() else { return Ok(None) };
        inspect(move || match arena.current_frame()? {
            Some(frame) => Ok(Some(CameraFrameInspector::preview(&frame, geometry, request)?)),
            None => Ok(None),
        })
        .await
    }

    /// The QR codes of the current frame. No frame (`None`) is distinct from a frame without
    /// readable codes.
    pub async fn read_codes(&self) -> Result<Option<Vec<CameraFrameCode>>, IosCameraRuntimeError> {
        let Some((arena, geometry)) = self.active_frame_source() else { return Ok(None) };
        inspect(move || match arena.current_frame()? {
            Some(frame) => Ok(Some(CameraFrameInspector::codes(&frame, geometry)?)),
            None => Ok(None),
        })
        .await
    }
}

async fn inspect<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, IosCameraRuntimeError> + Send + 'static,
) -> Result<T, IosCameraRuntimeError> {
    match tokio::task::spawn_blocking(work).await {
        Ok(result) => result,
        Err(error) => Err(IosCameraRuntimeError::ProducerFailed(error.to_string())),
    }
}

fn next_generation(generation: u64) -> u64 {
    generation.wrapping_add(1).max(1)
}

fn make_producer(
    source: &IosCameraRuntimeSource,
    geometry: CameraPixelGeometry,
    arena: Arc<CameraFrameArena>,
) -> Result<Producer, IosCameraRuntimeError> {
    Ok(match source.clone() {
        IosCameraRuntimeSource::Image { file_path, fit, mirror } => {
            Arc::new(CameraImageProducer::new(file_path, fit, mirror, geometry, arena))
        }
        IosCameraRuntimeSource::Video { file_path, fit, mirror } => {
            Arc::new(CameraVideoProducer::new(file_path, fit, mirror, geometry, arena))
        }
        IosCameraRuntimeSource::Webcam { device_id, fit, mirror } => {
            Arc::new(CameraWebcamProducer::new(device_id, fit, mirror, geometry, arena))
        }
    })
}

#[cfg(test)]
#[path = "tests/camera_runtime.rs"]
mod tests;
