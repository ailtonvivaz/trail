//! Bookkeeping of one stream: acknowledges every push without asking the provider to stop, and
//! finishes the consumer's stream exactly once, on the final reply, a lost connection, a push it
//! cannot read, or silence before the first push.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::stream::ThrowingEventSender;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::channel::{IosCoreDeviceChannel, IosCoreDeviceStreamEvent};
use crate::native::XpcObject;
use crate::protocol::IosCoreDeviceWire;

pub(crate) type Elements<T> = Box<dyn Fn(&XpcObject) -> TrailResult<Vec<T>> + Send + Sync>;

#[derive(Default)]
struct State {
    received: bool,
    finished: bool,
}

pub(crate) struct IosCoreDeviceSubscription<T> {
    action: &'static str,
    channel: Arc<dyn IosCoreDeviceChannel>,
    sender: ThrowingEventSender<T, TrailError>,
    elements: Elements<T>,
    state: Mutex<State>,
}

impl<T> IosCoreDeviceSubscription<T> {
    pub(crate) fn new(
        action: &'static str,
        channel: Arc<dyn IosCoreDeviceChannel>,
        sender: ThrowingEventSender<T, TrailError>,
        elements: Elements<T>,
    ) -> Self {
        Self { action, channel, sender, elements, state: Mutex::new(State::default()) }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn handle(&self, event: IosCoreDeviceStreamEvent) {
        match event {
            IosCoreDeviceStreamEvent::Pushed(message) => {
                {
                    let mut state = self.lock();
                    state.received = true;
                    if state.finished {
                        return;
                    }
                }
                match (self.elements)(&message) {
                    Ok(elements) => {
                        for element in elements {
                            self.sender.send(element);
                        }
                        self.channel.reply(&message, &mut |reply| {
                            reply.set(IosCoreDeviceWire::CANCELLATION_KEY, XpcObject::boolean(false));
                        });
                    }
                    Err(error) => {
                        LOG.debug(
                            "CoreDevice push unreadable",
                            &[("action", LogValue::private(self.action)), ("cause", LogValue::error(&error))],
                        );
                        self.finish(Some(error));
                    }
                }
            }
            IosCoreDeviceStreamEvent::FinalReply(reply) => {
                self.finish(IosCoreDeviceWire::validate(&reply, self.action).err());
            }
            IosCoreDeviceStreamEvent::ConnectionLost { interrupted } => {
                LOG.debug(
                    "CoreDevice stream lost its connection",
                    &[("action", LogValue::private(self.action)), ("interrupted", LogValue::public(interrupted))],
                );
                self.finish(Some(
                    TrailError::new(
                        TrailErrorCode::DeviceNotReady,
                        "The iOS Simulator CoreDevice stream ended unexpectedly.",
                    )
                    .retryable(true)
                    .detail("action", self.action),
                ));
            }
        }
    }

    pub(crate) fn expire_if_silent(&self) {
        if self.lock().received {
            return;
        }
        self.finish(Some(
            TrailError::new(TrailErrorCode::Timeout, "The iOS Simulator CoreDevice stream sent nothing in time.")
                .retryable(true)
                .detail("action", self.action),
        ));
    }

    fn finish(&self, error: Option<TrailError>) {
        if std::mem::replace(&mut self.lock().finished, true) {
            return;
        }
        match error {
            Some(error) => self.sender.fail(error),
            None => self.sender.finish(),
        }
        self.channel.cancel();
    }
}
