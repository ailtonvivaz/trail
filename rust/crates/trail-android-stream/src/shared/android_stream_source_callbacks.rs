//! Serializes a producer's callbacks in emission order, and silences them after stop or the first
//! terminal.

use std::sync::{Mutex, MutexGuard, PoisonError};

use trail_base::TrailError;

use super::android_screen_stream_source::{
    AndroidScreenStreamEventHandler, AndroidScreenStreamSourceEvent, AndroidScreenStreamTerminalHandler,
};

type Handlers = Option<(AndroidScreenStreamEventHandler, AndroidScreenStreamTerminalHandler)>;

pub struct AndroidStreamSourceCallbacks {
    /// Held while a callback runs, so no two ever overlap and none follows the terminal.
    handlers: Mutex<Handlers>,
}

impl AndroidStreamSourceCallbacks {
    pub fn new(on_event: AndroidScreenStreamEventHandler, on_terminal: AndroidScreenStreamTerminalHandler) -> Self {
        Self { handlers: Mutex::new(Some((on_event, on_terminal))) }
    }

    fn lock(&self) -> MutexGuard<'_, Handlers> {
        self.handlers.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn emit(&self, event: AndroidScreenStreamSourceEvent) {
        if let Some((on_event, _)) = self.lock().as_ref() {
            on_event(event);
        }
    }

    pub fn finish(&self, error: TrailError) {
        let mut handlers = self.lock();
        if let Some((_, on_terminal)) = handlers.take() {
            on_terminal(error);
        }
    }

    pub fn stop(&self) {
        self.lock().take();
    }
}
