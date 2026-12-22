//! The Mac's microphone streamed to one Runner while the device records. Audio is sent in capture
//! order; when sending falls behind, the oldest audio is dropped rather than delaying what the
//! device hears.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use trail_android::{AndroidMicrophoneChannel, MAXIMUM_MICROPHONE_CHUNK_BYTES};
use trail_base::{Buffering, EventSender, event_stream};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{HostMicrophone, HostMicrophoneRecording, MicrophoneLevelMeter};

static LOG: Logger = Logger::new(Area::Android, "microphone");

/// About half a second of capture buffers.
const BACKLOG: usize = 24;

struct Running {
    capture: Box<dyn HostMicrophoneRecording>,
    sink: EventSender<Vec<u8>>,
    stopped: Arc<AtomicBool>,
}

pub struct LiveMicrophone {
    host: Arc<dyn HostMicrophone>,
    /// The Mac's input to play; none follows its default input.
    input: Option<String>,
    channel: Arc<dyn AndroidMicrophoneChannel>,
    on_level: Arc<dyn Fn(f64) + Send + Sync>,
    running: Mutex<Option<Running>>,
}

impl LiveMicrophone {
    pub fn new(
        host: Arc<dyn HostMicrophone>,
        input: Option<String>,
        channel: Arc<dyn AndroidMicrophoneChannel>,
        on_level: Arc<dyn Fn(f64) + Send + Sync>,
    ) -> Self {
        Self { host, input, channel, on_level, running: Mutex::default() }
    }

    /// Opens the Mac's microphone unless it is already open; false when it could not open.
    pub fn start(&self, on_failure: Arc<dyn Fn() + Send + Sync>) -> bool {
        let mut running = self.running.lock().unwrap_or_else(PoisonError::into_inner);
        if running.is_some() {
            return true;
        }
        let (sink, mut audio) = event_stream::<Vec<u8>>(Buffering::Newest(BACKLOG));
        let meter = MicrophoneLevelMeter::new(self.on_level.clone());
        let captured = sink.clone();
        let capture = self.host.capture(
            self.input.as_deref(),
            on_failure,
            Arc::new(move |pcm| {
                captured.send(pcm.to_vec());
                meter.feed(pcm);
            }),
        );
        let capture = match capture {
            Ok(capture) => capture,
            Err(error) => {
                LOG.debug("Could not open the Mac's microphone", &[("error", LogValue::error(&error))]);
                sink.finish();
                return false;
            }
        };
        let channel = self.channel.clone();
        let stopped = Arc::new(AtomicBool::new(false));
        let ended = stopped.clone();
        // Never cancelled: a Runner exchange cut in the middle closes the whole connection. A stop
        // ends the loop between two exchanges instead.
        tokio::spawn(async move {
            while let Some(chunk) = audio.next().await {
                if ended.load(Ordering::SeqCst) {
                    return;
                }
                for part in Self::parts(&chunk) {
                    if let Err(error) = channel.stream(part).await {
                        // The Runner is gone; its end stops this capture.
                        LOG.debug("Could not send the Mac's microphone audio", &[("error", LogValue::error(&error))]);
                        return;
                    }
                }
            }
        });
        *running = Some(Running { capture, sink, stopped });
        true
    }

    /// Closes the Mac's microphone. Idempotent.
    pub fn stop(&self) {
        let current = self.running.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(current) = current {
            current.stopped.store(true, Ordering::SeqCst);
            current.capture.stop();
            current.sink.finish();
        }
    }

    /// Whole 16-bit samples, each part within the Runner's chunk limit.
    pub fn parts(chunk: &[u8]) -> impl Iterator<Item = &[u8]> {
        chunk[..chunk.len() - chunk.len() % 2].chunks(MAXIMUM_MICROPHONE_CHUNK_BYTES)
    }
}
