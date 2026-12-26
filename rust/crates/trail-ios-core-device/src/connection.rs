//! Live channel into a simulator guest service, over the same host-to-simulator recipe the
//! `dtuhidd` transport uses. Unlike the digitizer channel this one also routes peer-pushed
//! messages, which the CoreDevice stream actions (`displayinfoupdates`, `streamhingeangle`)
//! deliver on the request's connection.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_ios_toolchain::native::PlatformObject;
use trail_logging::LogValue;

use crate::channel::{IosCoreDeviceChannel, IosCoreDeviceStreamEvent, IosCoreDeviceStreamHandler};
use crate::native::{
    SimulatorConnectionFailure, SuspendedXpcConnection, XpcConnection, XpcDictionary, XpcEvent, XpcObject,
    connect_simulator_service,
};

#[derive(Default)]
struct State {
    invalidated: bool,
    stream_handler: Option<IosCoreDeviceStreamHandler>,
}

/// Shared with the connection's handlers, which must not retain the connection object.
#[derive(Clone, Default)]
struct LockedState(Arc<Mutex<State>>);

impl LockedState {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every critical section leaves the state whole.
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Takes the stream handler, so it is called and dropped outside the lock.
    fn take_handler(&self) -> Option<IosCoreDeviceStreamHandler> {
        self.lock().stream_handler.take()
    }
}

pub struct IosCoreDeviceXpcConnection {
    connection: XpcConnection,
    service: String,
    state: LockedState,
}

impl IosCoreDeviceXpcConnection {
    /// Connects to `service` in the booted simulator `device` (a CoreSimulator `SimDevice`). It
    /// blocks on the CoreSimulator lookup.
    pub fn connect(device: &PlatformObject, service: &str) -> TrailResult<Self> {
        let connection = connect_simulator_service(device, service).map_err(|failure| match failure {
            SimulatorConnectionFailure::SymbolsMissing => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This macOS does not expose the simulator XPC endpoint symbols.",
            ),
            SimulatorConnectionFailure::LookupUnavailable => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "CoreSimulator does not expose guest service lookup.",
            ),
            // A runtime that never vends the feature and a guest still booting look alike here.
            SimulatorConnectionFailure::NotPublished(cause) => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator does not publish this CoreDevice service.",
            )
            .retryable(true)
            .detail("service", service)
            .detail("cause", cause),
            SimulatorConnectionFailure::NotCreated => TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The iOS Simulator CoreDevice connection could not be created.",
            )
            .retryable(true)
            .detail("service", service),
        })?;
        Ok(Self::new(connection, service))
    }

    /// Takes an unresumed connection; tests pass one to an in-process anonymous listener.
    pub fn new(connection: SuspendedXpcConnection, service: &str) -> Self {
        let state = LockedState::default();
        let handlers = state.clone();
        let name = service.to_owned();
        let connection = connection.resume(&format!("app.vivaz.trail.coredevice.{service}"), move |event| {
            let invalid = match event {
                XpcEvent::Message(message) => {
                    // Cloned out so the handler runs outside the lock.
                    let handler = handlers.lock().stream_handler.clone();
                    match handler {
                        Some(handler) => handler(IosCoreDeviceStreamEvent::Pushed(message)),
                        None => LOG.debug(
                            "CoreDevice pushed a message outside a stream",
                            &[("service", LogValue::private(&name))],
                        ),
                    }
                    return;
                }
                XpcEvent::ConnectionInvalid => true,
                XpcEvent::ConnectionInterrupted | XpcEvent::OtherError => false,
            };
            let handler = {
                let mut current = handlers.lock();
                if invalid {
                    current.invalidated = true;
                }
                current.stream_handler.take()
            };
            LOG.debug(
                "CoreDevice connection event",
                &[("service", LogValue::private(&name)), ("invalid", LogValue::public(invalid))],
            );
            if let Some(handler) = handler {
                handler(IosCoreDeviceStreamEvent::ConnectionLost { interrupted: !invalid });
            }
        });
        Self { connection, service: service.to_owned(), state }
    }

    fn failure(&self, code: TrailErrorCode, message: &str) -> TrailError {
        TrailError::new(code, message).retryable(true).detail("service", &self.service)
    }

    fn invalidated(&self) -> TrailError {
        self.failure(TrailErrorCode::DeviceNotReady, "The iOS Simulator CoreDevice connection was invalidated.")
    }

    fn unavailable(&self) -> TrailError {
        self.failure(TrailErrorCode::DeviceNotReady, "The iOS Simulator CoreDevice service is unavailable.")
    }
}

#[async_trait]
impl IosCoreDeviceChannel for IosCoreDeviceXpcConnection {
    async fn request(&self, message: XpcObject, timeout: Duration) -> TrailResult<XpcObject> {
        if self.is_invalidated() {
            return Err(self.invalidated());
        }
        let (sender, receiver) = oneshot::channel::<Option<XpcObject>>();
        let sender = Mutex::new(Some(sender));
        let state = self.state.clone();
        self.connection.send_with_reply(&message, move |event| {
            let reply = match event {
                XpcEvent::Message(reply) => Some(reply),
                XpcEvent::ConnectionInvalid => {
                    state.lock().invalidated = true;
                    None
                }
                XpcEvent::ConnectionInterrupted | XpcEvent::OtherError => None,
            };
            if let Some(sender) = sender.lock().unwrap_or_else(PoisonError::into_inner).take() {
                // The caller may have stopped waiting; then nobody reads the reply.
                let _ = sender.send(reply);
            }
        });
        match tokio::time::timeout(timeout, receiver).await {
            Ok(Ok(Some(reply))) => Ok(reply),
            Ok(_) => Err(self.unavailable()),
            Err(_) => {
                Err(self
                    .failure(TrailErrorCode::Timeout, "The iOS Simulator CoreDevice service did not reply in time."))
            }
        }
    }

    fn send(&self, message: &XpcObject) -> TrailResult<()> {
        if self.is_invalidated() {
            return Err(self.invalidated());
        }
        self.connection.send(message);
        Ok(())
    }

    fn stream(&self, message: &XpcObject, events: IosCoreDeviceStreamHandler) {
        let accepted = {
            let mut current = self.state.lock();
            if current.invalidated || current.stream_handler.is_some() {
                false
            } else {
                current.stream_handler = Some(events.clone());
                true
            }
        };
        if !accepted {
            events(IosCoreDeviceStreamEvent::ConnectionLost { interrupted: false });
            return;
        }
        let state = self.state.clone();
        self.connection.send_with_reply(message, move |event| {
            let Some(handler) = state.take_handler() else { return };
            handler(match event {
                XpcEvent::Message(reply) => IosCoreDeviceStreamEvent::FinalReply(reply),
                XpcEvent::ConnectionInterrupted => IosCoreDeviceStreamEvent::ConnectionLost { interrupted: true },
                XpcEvent::ConnectionInvalid | XpcEvent::OtherError => {
                    IosCoreDeviceStreamEvent::ConnectionLost { interrupted: false }
                }
            });
        });
    }

    fn reply(&self, message: &XpcObject, fill: &mut dyn FnMut(&mut XpcDictionary)) {
        self.connection.reply(message, fill);
    }

    fn is_invalidated(&self) -> bool {
        self.state.lock().invalidated
    }

    fn cancel(&self) {
        let handler = {
            let mut current = self.state.lock();
            current.invalidated = true;
            current.stream_handler.take()
        };
        // Dropping the handler may end a stream, which cancels this connection again.
        drop(handler);
        self.connection.cancel();
    }
}
