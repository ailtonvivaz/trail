//! The one remote-AX connection of a Session's generation: opened lazily on first use, opened again
//! for each application Trail starts, kept while the Session lives, closed with
//! `clientNeedsAccessibility: NO` at the end. A dropped generation takes the connection with it; the
//! next lease opens a new one.
//!
//! A request that times out poisons the client (answers have no id). The session then opens a fresh
//! connection: if it answers `deviceAPIVersion` within `probe_timeout` the first one was a one-off
//! and the read is tried once more; if the fresh one is silent too, the phone's `axauditd` is stuck
//! and the error says so, with the restart action available.

use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_device::{DeviceDisconnection, PhysicalDeviceDiagnostic};
use trail_ios_device_contracts::{IosDeviceByteTransportFailure, IosDeviceRemoteAxOpening};
use trail_logging::{Area, LogValue, Logger};

use crate::ios_device_accessibility_reader::IosDeviceAccessibilityReader;
use crate::ios_device_ax_error::IosDeviceAxError;
use crate::remote_ax_client::{RemoteAxClient, RemoteAxError};

static LOG: Logger = Logger::new(Area::Ios, "device-ax-session");

#[derive(Default)]
struct State {
    client: Option<Arc<RemoteAxClient>>,
    closed: bool,
    /// The last probe failure that was logged, so a phone that stays unresponsive logs once, not
    /// per probe.
    last_probe_failure: Option<String>,
}

pub struct IosDeviceRemoteAxSession {
    opener: Arc<dyn IosDeviceRemoteAxOpening>,
    device_id: DeviceId,
    generation_alive: Arc<dyn Fn() -> bool + Send + Sync>,
    request_timeout: Duration,
    probe_timeout: Duration,
    state: Mutex<State>,
}

impl IosDeviceRemoteAxSession {
    pub const DEFAULT_REQUEST_TIMEOUT: Duration = Duration::from_secs(3);
    pub const DEFAULT_PROBE_TIMEOUT: Duration = Duration::from_secs(2);

    pub fn new(
        opener: Arc<dyn IosDeviceRemoteAxOpening>,
        device_id: DeviceId,
        generation_alive: Arc<dyn Fn() -> bool + Send + Sync>,
        request_timeout: Duration,
        probe_timeout: Duration,
    ) -> Self {
        Self {
            opener,
            device_id,
            generation_alive,
            request_timeout,
            probe_timeout,
            state: Mutex::new(State::default()),
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Runs `body` with a reader over the live connection, recovering once from a dead one (see the
    /// module).
    pub async fn with_reader<T, F, Fut>(&self, body: F) -> Result<T, IosDeviceAxError>
    where
        F: Fn(IosDeviceAccessibilityReader) -> Fut,
        Fut: Future<Output = Result<T, IosDeviceAxError>>,
    {
        if self.lock().closed {
            return Err(self.session_closed().into());
        }
        let read = async |timeout: Duration, probing: bool| {
            let live = self.live_client(timeout).await?;
            let result = body(IosDeviceAccessibilityReader::new(live.clone())).await;
            if result.as_ref().is_err_and(|error| probing || is_link_failure(error)) {
                self.discard_client(Some(&live)).await;
            }
            result
        };
        match read(RemoteAxClient::HANDSHAKE_TIMEOUT, false).await {
            Ok(value) => return Ok(value),
            Err(error) if !is_link_failure(&error) => return Err(self.translate(error)),
            Err(_) => LOG.debug("remote AX connection failed; probing with a new one", &[]),
        }
        if !(self.generation_alive)() {
            return Err(TrailError::device_disconnected(&self.device_id).into());
        }
        read(self.probe_timeout, true).await.map_err(|error| self.translate(error))
    }

    /// Opens a new connection for an application about to start.
    ///
    /// SwiftUI gives its tabs their identifiers only if a client needs accessibility when it builds
    /// them: without that, the application never has them. The phone tells the applications it starts
    /// of a client that connected in the last seconds, not always of an older one (iOS 27.3).
    pub async fn renew(&self) {
        self.discard_client(None).await;
        // Silent or not, the application starts: a reading is what says the service does not answer.
        self.service_responds(None).await;
    }

    /// Whether the service answers a handshake now: the probe of `accessibility_service_unresponsive`.
    pub async fn service_responds(&self, timeout: Option<Duration>) -> bool {
        if self.lock().closed {
            return false;
        }
        let handshake_timeout = timeout.unwrap_or(self.probe_timeout).min(self.probe_timeout);
        if handshake_timeout.is_zero() {
            return false;
        }
        match self.live_client(handshake_timeout).await {
            Ok(_) => {
                self.lock().last_probe_failure = None;
                true
            }
            Err(error) => {
                let failure = format!("{error:?}");
                let changed = {
                    let mut state = self.lock();
                    let changed = state.last_probe_failure.as_deref() != Some(failure.as_str());
                    state.last_probe_failure = Some(failure);
                    changed
                };
                if changed {
                    LOG.debug(
                        "remote AX service did not answer the probe",
                        &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
                    );
                }
                false
            }
        }
    }

    /// Drops the connection without the goodbye (`clientNeedsAccessibility: NO`): the daemon behind
    /// it is frozen or about to be killed (restart), so there is nobody to tell. The next use opens
    /// a new one.
    pub async fn reset(&self) {
        let old = self.lock().client.take();
        if let Some(old) = old {
            old.close_silently().await;
        }
    }

    /// Closes the connection, telling the phone this client is gone. Idempotent.
    pub async fn shutdown(&self) {
        let client = {
            let mut state = self.lock();
            state.closed = true;
            state.client.clone()
        };
        if let Some(client) = client {
            client.close().await;
        }
        self.lock().client = None;
    }

    async fn live_client(&self, handshake_timeout: Duration) -> Result<Arc<RemoteAxClient>, IosDeviceAxError> {
        {
            let mut state = self.lock();
            if let Some(client) = state.client.as_ref().filter(|client| client.is_usable()) {
                return Ok(client.clone());
            }
            state.client = None;
        }
        let started = Instant::now();
        let transport = self.opener.open_remote_ax(handshake_timeout).await?;
        let remaining = handshake_timeout.saturating_sub(started.elapsed());
        if remaining.is_zero() {
            transport.close().await;
            return Err(RemoteAxError::HandshakeFailed(
                "The remote AX channel used the full handshake budget while opening.".into(),
            )
            .into());
        }
        let opened = Arc::new(RemoteAxClient::open(transport, self.request_timeout, remaining).await?);
        let closed = {
            let mut state = self.lock();
            if !state.closed {
                state.client = Some(opened.clone());
            }
            state.closed
        };
        if closed {
            opened.close().await;
            return Err(self.session_closed().into());
        }
        Ok(opened)
    }

    async fn discard_client(&self, failed: Option<&Arc<RemoteAxClient>>) {
        // A read interrupted by an app launch can finish after renewal. Its failure belongs
        // to the old connection, never to the one keeping the new app accessible.
        let old = self.lock().client.take_if(|live| failed.is_none_or(|one| Arc::ptr_eq(live, one)));
        if let Some(old) = old {
            old.close().await;
        }
    }

    fn translate(&self, error: IosDeviceAxError) -> IosDeviceAxError {
        match error {
            IosDeviceAxError::Transport(IosDeviceByteTransportFailure::ServiceUnavailable(_)) => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iPhone does not offer its accessibility service. Mount the developer disk image (Developer \
                 Mode on, device trusted), then retry.",
            )
            .detail("reason", PhysicalDeviceDiagnostic::DeveloperDiskImageMissing.as_str())
            .detail("deviceId", self.device_id.as_str())
            .into(),
            IosDeviceAxError::Transport(_) => self.unresponsive().into(),
            IosDeviceAxError::Remote(_) => {
                if (self.generation_alive)() {
                    self.unresponsive().into()
                } else {
                    TrailError::device_disconnected(&self.device_id).into()
                }
            }
            other @ (IosDeviceAxError::Read(_) | IosDeviceAxError::Trail(_)) => other,
        }
    }

    fn unresponsive(&self) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The iPhone's accessibility service stopped answering. Restart it (trail accessibility restart-service) \
             and retry.",
        )
        .retryable(true)
        .detail("reason", PhysicalDeviceDiagnostic::AccessibilityServiceUnresponsive.as_str())
        .detail("deviceId", self.device_id.as_str())
    }

    fn session_closed(&self) -> TrailError {
        TrailError::new(TrailErrorCode::DeviceNotReady, "The physical device session is closed.")
            .retryable(true)
            .detail("deviceId", self.device_id.as_str())
            .detail("reason", "session_closed")
    }
}

fn is_link_failure(error: &IosDeviceAxError) -> bool {
    match error {
        IosDeviceAxError::Remote(_) => true,
        IosDeviceAxError::Transport(failure) => {
            !matches!(failure, IosDeviceByteTransportFailure::ServiceUnavailable(_))
        }
        IosDeviceAxError::Read(_) | IosDeviceAxError::Trail(_) => false,
    }
}
