//! The Mac's microphone, as a provider that plays it into a device uses it.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{EventStream, TrailResult};

use super::{MicrophoneInput, MicrophoneLevelMeter};

/// Headerless mono signed 16-bit PCM at 48 kHz, in capture order.
pub type PcmSink = Arc<dyn Fn(&[u8]) + Send + Sync>;

/// A running capture of the Mac's microphone.
pub trait HostMicrophoneRecording: Send + Sync {
    /// Releases the Mac's microphone. Idempotent.
    fn stop(&self);
}

/// The host's microphone: its authorization (read without asking), the request only an explicit
/// choice of it may make, its inputs, and a capture from one of them.
#[async_trait]
pub trait HostMicrophone: Send + Sync {
    fn permission(&self) -> String;

    async fn request_access(&self) -> TrailResult<()>;

    /// The inputs as the system names them. Reading them never asks for access.
    fn inputs(&self) -> Vec<MicrophoneInput> {
        Vec::new()
    }

    fn default_input(&self) -> Option<String> {
        None
    }

    /// Signals each change of `inputs` or `default_input`.
    fn changes(&self) -> Option<EventStream<()>> {
        None
    }

    /// Starts capturing `input` (none: the default input) at once. `on_failure` runs once if the
    /// capture stops on its own (the input was unplugged, the session was interrupted).
    fn capture(
        &self,
        input: Option<&str>,
        on_failure: Arc<dyn Fn() + Send + Sync>,
        on_pcm: PcmSink,
    ) -> TrailResult<Box<dyn HostMicrophoneRecording>>;
}

/// Opens `input` (none: the default one) only to measure it, ten readings a second.
pub fn monitor_host_microphone(
    host: &dyn HostMicrophone,
    input: Option<&str>,
    on_level: Arc<dyn Fn(f64) + Send + Sync>,
    on_failure: Arc<dyn Fn() + Send + Sync>,
) -> TrailResult<Box<dyn HostMicrophoneRecording>> {
    let meter = MicrophoneLevelMeter::new(on_level);
    host.capture(input, on_failure, Arc::new(move |pcm| meter.feed(pcm)))
}
