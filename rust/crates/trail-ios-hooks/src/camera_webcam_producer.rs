use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use async_trait::async_trait;
use trail_base::{ChangeSignal, EventStream};

use crate::camera_frame_arena::CameraFrameArena;
use crate::camera_frame_composer::{CameraFrameComposer, CameraFrameFit, CameraPixelGeometry};
use crate::camera_frame_producer::{CameraFrameProducing, CameraProducerHealth};
use crate::camera_host_catalog::{CameraHostAuthorization, CameraHostCatalog};
use crate::camera_runtime_error::IosCameraRuntimeError;
use crate::native::capture::{CaptureSession, capture_device_id};
use crate::native::image::{CameraImage, CameraImageContext};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The health of a capture, written by AVFoundation's frame queue and by capture notifications.
pub(crate) struct CameraWebcamProducerState {
    health: Mutex<CameraProducerHealth>,
    /// Fires on each change the producer makes on its own: running to failed (a decode error, a
    /// capture runtime error, the camera unplugged) and failed back to running (frames again).
    pub(crate) signal: ChangeSignal<()>,
}

impl Default for CameraWebcamProducerState {
    fn default() -> Self {
        Self { health: Mutex::new(CameraProducerHealth::Idle), signal: ChangeSignal::new() }
    }
}

impl CameraWebcamProducerState {
    pub(crate) fn read(&self) -> CameraProducerHealth {
        lock(&self.health).clone()
    }

    pub(crate) fn set_running(&self) {
        *lock(&self.health) = CameraProducerHealth::Running { last_frame_at: None };
    }

    pub(crate) fn set_idle(&self) {
        *lock(&self.health) = CameraProducerHealth::Idle;
    }

    /// A frame reached the arena. Ignored once stopped (a frame still in flight during `stop`).
    pub(crate) fn record_frame(&self) {
        let recovered = {
            let mut health = lock(&self.health);
            if *health == CameraProducerHealth::Idle {
                false
            } else {
                let failed = matches!(*health, CameraProducerHealth::Failed(_));
                *health = CameraProducerHealth::Running { last_frame_at: Some(Instant::now()) };
                failed
            }
        };
        if recovered {
            self.signal.notify_all();
        }
    }

    /// The producer failed on its own. The first failure is kept (a runtime error is followed by
    /// the session stopping); a failure after `stop` began is the stop itself and is ignored.
    pub(crate) fn record_failure(&self, message: String) {
        let failed = {
            let mut health = lock(&self.health);
            let running = matches!(*health, CameraProducerHealth::Running { .. });
            if running {
                *health = CameraProducerHealth::Failed(message);
            }
            running
        };
        if failed {
            self.signal.notify_all();
        }
    }
}

pub struct CameraWebcamProducer {
    device_id: Option<String>,
    fit: CameraFrameFit,
    mirror: bool,
    geometry: CameraPixelGeometry,
    arena: Arc<CameraFrameArena>,
    state: Arc<CameraWebcamProducerState>,
    session: Mutex<Option<CaptureSession>>,
    prepared_device_id: Mutex<Option<String>>,
}

impl CameraWebcamProducer {
    pub fn new(
        device_id: Option<String>,
        fit: CameraFrameFit,
        mirror: bool,
        geometry: CameraPixelGeometry,
        arena: Arc<CameraFrameArena>,
    ) -> Self {
        Self {
            device_id,
            fit,
            mirror,
            geometry,
            arena,
            state: Arc::default(),
            session: Mutex::new(None),
            prepared_device_id: Mutex::new(None),
        }
    }

    fn open(&self, device_id: &str) -> Result<CaptureSession, IosCameraRuntimeError> {
        let (fit, mirror, geometry) = (self.fit, self.mirror, self.geometry);
        let arena = self.arena.clone();
        let state = self.state.clone();
        let context = CameraImageContext::new();
        let failures = self.state.clone();
        CaptureSession::new(
            device_id,
            Box::new(move |buffer| {
                let Some(image) = CameraImage::from_pixel_buffer(&context, buffer) else { return };
                let published = CameraFrameComposer::compose(&image, geometry, fit, mirror)
                    .map_err(IosCameraRuntimeError::from)
                    .and_then(|frame| {
                        arena
                            .publish(
                                CameraFrameComposer::dimension(frame.width),
                                CameraFrameComposer::dimension(frame.height),
                                &frame.bgra,
                            )
                            .map_err(IosCameraRuntimeError::from)
                    });
                match published {
                    Ok(_) => state.record_frame(),
                    Err(error) => state.record_failure(error.to_string()),
                }
            }),
            Arc::new(move |message| failures.record_failure(message)),
        )
    }
}

#[async_trait]
impl CameraFrameProducing for CameraWebcamProducer {
    /// Preparing is the person choosing the camera, the only moment Trail asks for the grant.
    async fn prepare(&self) -> Result<(), IosCameraRuntimeError> {
        let authorization = CameraHostCatalog::request_authorization_if_needed().await;
        if authorization != CameraHostAuthorization::Authorized {
            return Err(IosCameraRuntimeError::HostCameraUnauthorized(authorization));
        }
        let Some(device) = capture_device_id(self.device_id.as_deref()) else {
            return Err(IosCameraRuntimeError::InvalidSource(match &self.device_id {
                Some(id) => format!("Host camera '{id}' was not found"),
                None => "No host camera is available".to_owned(),
            }));
        };
        *lock(&self.prepared_device_id) = Some(device);
        Ok(())
    }

    async fn start(&self) -> Result<(), IosCameraRuntimeError> {
        if lock(&self.session).is_some() {
            return Ok(());
        }
        if lock(&self.prepared_device_id).is_none() {
            self.prepare().await?;
        }
        let device_id = lock(&self.prepared_device_id).clone();
        let Some(device_id) = device_id else {
            return Err(IosCameraRuntimeError::InvalidSource(
                "The prepared host camera is no longer available".to_owned(),
            ));
        };
        let session = self.open(&device_id)?;
        self.state.set_running();
        // `startRunning` blocks until the camera is up.
        let session = tokio::task::spawn_blocking(move || {
            let running = session.start();
            (session, running)
        })
        .await;
        match session {
            Ok((session, true)) => {
                *lock(&self.session) = Some(session);
                Ok(())
            }
            _ => {
                self.state.set_idle();
                Err(IosCameraRuntimeError::ProducerFailed("Host camera capture did not start".to_owned()))
            }
        }
    }

    async fn stop(&self) {
        // Idle first: the session stopping below, and a frame still in flight, are not failures.
        self.state.set_idle();
        let session = lock(&self.session).take();
        if let Some(session) = session {
            // Dropping the session stops it and waits for the frame queue to drain.
            if let Err(error) = tokio::task::spawn_blocking(move || drop(session)).await {
                crate::LOG.debug(
                    "The camera capture did not stop cleanly",
                    &[("cause", trail_logging::LogValue::error(&error))],
                );
            }
        }
        self.state.set_idle();
    }

    fn health(&self) -> CameraProducerHealth {
        self.state.read()
    }

    fn health_changes(&self) -> EventStream<()> {
        self.state.signal.changes(None)
    }
}
