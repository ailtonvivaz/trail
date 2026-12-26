//! Speech rendered to audio by the Mac's synthesizer. Writing to buffers plays nothing.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::{NSObjectProtocol, ProtocolObject};
use objc2::{AllocAnyThread, DefinedClass, define_class, msg_send};
use objc2_avf_audio::{
    AVAudioBuffer, AVSpeechBoundary, AVSpeechSynthesisVoice, AVSpeechSynthesizer, AVSpeechSynthesizerDelegate,
    AVSpeechUtterance,
};
use objc2_foundation::{NSObject, NSString};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::pooled;

use super::{MicrophonePcmRenderer, PcmBuffer};

/// An unavailable speech service may never send its terminal buffer.
const SYNTHESIS_LIMIT: Duration = Duration::from_secs(60);
const CANCELLATION_CHECK: Duration = Duration::from_millis(50);

/// The audio of one utterance, answered once.
struct SpeechResult {
    renderer: Mutex<Option<MicrophonePcmRenderer>>,
    answer: Sender<TrailResult<Vec<u8>>>,
}

impl SpeechResult {
    fn answer(&self, result: TrailResult<Vec<u8>>) {
        // Only the first answer is read; the receiver may be gone.
        let _ = self.answer.send(result);
    }

    fn receive(&self, buffer: &AVAudioBuffer) {
        let Some(pcm) = PcmBuffer::retain(buffer) else {
            self.answer(Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The selected voice did not provide PCM audio.",
            )));
            return;
        };
        if pcm.frames() == 0 {
            self.finish();
            return;
        }
        let appended = self
            .renderer
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_mut()
            .map_or(Ok(()), |renderer| renderer.append(&pcm));
        if let Err(error) = appended {
            self.answer(Err(error));
        }
    }

    fn finish(&self) {
        let renderer = self.renderer.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(mut renderer) = renderer {
            self.answer(renderer.finish());
        }
    }
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements and the class does not implement Drop.
    #[unsafe(super(NSObject))]
    #[ivars = Arc<SpeechResult>]
    struct SpeechDelegate;

    // SAFETY: NSObjectProtocol has no requirements beyond NSObject's.
    unsafe impl NSObjectProtocol for SpeechDelegate {}

    // SAFETY: the method's signature is the protocol's.
    unsafe impl AVSpeechSynthesizerDelegate for SpeechDelegate {
        #[unsafe(method(speechSynthesizer:didFinishSpeechUtterance:))]
        fn did_finish(&self, _synthesizer: &AVSpeechSynthesizer, _utterance: &AVSpeechUtterance) {
            self.ivars().finish();
        }
    }
);

impl SpeechDelegate {
    fn new(result: Arc<SpeechResult>) -> Retained<Self> {
        let this = Self::alloc().set_ivars(result);
        // SAFETY: NSObject's init on a freshly allocated instance with its ivars set.
        unsafe { msg_send![super(this), init] }
    }
}

fn voice_for(voice: Option<&str>, language: Option<&str>) -> TrailResult<Option<Retained<AVSpeechSynthesisVoice>>> {
    let invalid = |message: &str| TrailError::new(TrailErrorCode::InvalidArgument, message);
    if let Some(voice) = voice {
        // SAFETY: reads of the installed voices.
        let available = unsafe { AVSpeechSynthesisVoice::speechVoices() };
        let found = available
            .iter()
            // SAFETY: a read of a voice.
            .find(|candidate| unsafe { candidate.identifier() }.to_string() == voice)
            .or_else(|| {
                available.iter().find(|candidate| {
                    // SAFETY: reads of a voice.
                    let (name, spoken) = unsafe { (candidate.name(), candidate.language()) };
                    name.to_string() == voice && language.is_none_or(|language| spoken.to_string() == language)
                })
            });
        return found.map(Some).ok_or_else(|| invalid("Choose a voice installed on the Mac."));
    }
    let Some(language) = language else { return Ok(None) };
    // SAFETY: looks a voice up by its language code.
    unsafe { AVSpeechSynthesisVoice::voiceWithLanguage(Some(&NSString::from_str(language))) }
        .map(Some)
        .ok_or_else(|| invalid("Choose an available speech language."))
}

/// Blocks until the audio is rendered, `cancelled`, or the synthesizer takes too long.
pub(crate) fn synthesize_speech(
    text: &str,
    voice: Option<&str>,
    language: Option<&str>,
    cancelled: &AtomicBool,
) -> TrailResult<Vec<u8>> {
    pooled(|| {
        // SAFETY: a new utterance of the text.
        let utterance = unsafe { AVSpeechUtterance::speechUtteranceWithString(&NSString::from_str(text)) };
        if let Some(voice) = voice_for(voice, language)? {
            // SAFETY: an installed voice on an utterance not yet spoken.
            unsafe { utterance.setVoice(Some(&voice)) };
        }
        let (answer, answered) = mpsc::channel();
        let result = Arc::new(SpeechResult { renderer: Mutex::new(Some(MicrophonePcmRenderer::default())), answer });
        let delegate = SpeechDelegate::new(result.clone());
        // SAFETY: a new synthesizer, used from this thread.
        let synthesizer = unsafe { AVSpeechSynthesizer::new() };
        let received = result.clone();
        let callback = RcBlock::new(move |buffer: std::ptr::NonNull<AVAudioBuffer>| {
            // SAFETY: the buffer is alive for the length of the callback.
            received.receive(unsafe { buffer.as_ref() });
        });
        // SAFETY: the delegate outlives its registration, the synthesizer copies the callback, and
        // the callback's state is behind a lock.
        unsafe {
            synthesizer.setDelegate(Some(ProtocolObject::from_ref(&*delegate)));
            synthesizer.writeUtterance_toBufferCallback(&utterance, RcBlock::as_ptr(&callback));
        }
        let deadline = Instant::now() + SYNTHESIS_LIMIT;
        let outcome = loop {
            match answered.recv_timeout(CANCELLATION_CHECK) {
                Ok(outcome) => break outcome,
                Err(RecvTimeoutError::Disconnected) => {
                    break Err(TrailError::new(TrailErrorCode::Cancelled, "Speech synthesis was cancelled."));
                }
                Err(RecvTimeoutError::Timeout) if cancelled.load(Ordering::SeqCst) => {
                    break Err(TrailError::new(TrailErrorCode::Cancelled, "Speech synthesis was cancelled."));
                }
                Err(RecvTimeoutError::Timeout) if Instant::now() >= deadline => {
                    break Err(TrailError::new(TrailErrorCode::Timeout, "Speech synthesis timed out."));
                }
                Err(RecvTimeoutError::Timeout) => {}
            }
        };
        // SAFETY: detaches the delegate and stops whatever is still being written.
        unsafe {
            synthesizer.setDelegate(None);
            synthesizer.stopSpeakingAtBoundary(AVSpeechBoundary::Immediate);
        }
        outcome
    })
}
