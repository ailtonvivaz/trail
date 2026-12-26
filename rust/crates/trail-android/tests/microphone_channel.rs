//! The Runner microphone channel: the audio length first, then the audio in ordered chunks.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_android::{
    AndroidMicrophoneChannel, AndroidRunnerMicrophone, AndroidRunnerMicrophoneChannel, AndroidRunnerMicrophoneResult,
    AndroidRunnerMicrophoneState, AndroidRunnerSpeech, AndroidRunnerSpeechFailure, AndroidRunnerSpeechRequest,
    MAXIMUM_MICROPHONE_CHUNK_BYTES,
};
use trail_base::{Buffering, EventStream, TrailErrorCode, TrailResult, event_stream};

#[derive(Default)]
struct State {
    calls: Vec<String>,
    received: Vec<u8>,
    /// What each read of a speech answers, the last one first.
    speech: Vec<AndroidRunnerSpeech>,
}

struct Runner {
    state: Mutex<State>,
    set_result: AndroidRunnerMicrophoneResult,
    accepts_audio: bool,
}

impl Runner {
    fn new(set_result: AndroidRunnerMicrophoneResult, accepts_audio: bool) -> Arc<Self> {
        Arc::new(Self { state: Mutex::default(), set_result, accepts_audio })
    }

    fn accepting() -> Arc<Self> {
        Self::new(AndroidRunnerMicrophoneResult::new(true, None), true)
    }

    fn calls(&self) -> Vec<String> {
        self.state.lock().unwrap().calls.clone()
    }
}

#[async_trait]
impl AndroidRunnerMicrophone for Runner {
    async fn set_microphone(
        &self,
        package_name: &str,
        audio_bytes: usize,
        repeats: bool,
    ) -> TrailResult<AndroidRunnerMicrophoneResult> {
        let mode = if repeats { "loop" } else { "once" };
        self.state.lock().unwrap().calls.push(format!("set {package_name} {audio_bytes} {mode}"));
        Ok(self.set_result.clone())
    }

    async fn set_live_microphone(&self, _package_name: &str) -> TrailResult<AndroidRunnerMicrophoneResult> {
        Ok(AndroidRunnerMicrophoneResult::new(true, None))
    }

    async fn append_microphone_audio(&self, offset: usize, chunk: &[u8]) -> TrailResult<bool> {
        let mut state = self.state.lock().unwrap();
        state.calls.push(format!("audio {offset} {}", chunk.len()));
        state.received.extend_from_slice(chunk);
        Ok(self.accepts_audio)
    }

    async fn stream_microphone_audio(&self, _chunk: &[u8]) -> TrailResult<bool> {
        Ok(true)
    }

    async fn start_speech(&self, speech: &AndroidRunnerSpeechRequest) -> TrailResult<i64> {
        self.state.lock().unwrap().calls.push(format!("speak {}", speech.text));
        Ok(7)
    }

    async fn read_speech(&self, id: i64) -> TrailResult<AndroidRunnerSpeech> {
        let mut state = self.state.lock().unwrap();
        state.calls.push(format!("read {id}"));
        Ok(state.speech.pop().unwrap())
    }

    async fn clear_microphone(&self) -> TrailResult<AndroidRunnerMicrophoneResult> {
        Ok(AndroidRunnerMicrophoneResult::new(false, None))
    }

    async fn microphone_state(&self) -> TrailResult<AndroidRunnerMicrophoneState> {
        Ok(AndroidRunnerMicrophoneState { active: true, recording: false, recordings: 0 })
    }

    async fn microphone_changes(&self) -> TrailResult<EventStream<()>> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        sender.finish();
        Ok(stream)
    }
}

#[tokio::test]
async fn a_set_sends_the_audio_length_then_the_audio_in_ordered_chunks() {
    let runner = Runner::accepting();
    let chunk = MAXIMUM_MICROPHONE_CHUNK_BYTES;
    let pcm: Vec<u8> = (0..chunk * 2 + 6).map(|index| (index % 256) as u8).collect();

    let result = AndroidRunnerMicrophoneChannel::new(runner.clone()).set("com.example.app", &pcm, true).await.unwrap();

    assert_eq!(result, AndroidRunnerMicrophoneResult::new(true, None));
    assert_eq!(
        runner.calls(),
        [
            format!("set com.example.app {} loop", pcm.len()),
            format!("audio 0 {chunk}"),
            format!("audio {chunk} {chunk}"),
            format!("audio {} 6", chunk * 2),
        ]
    );
    assert_eq!(runner.state.lock().unwrap().received, pcm);
}

#[tokio::test]
async fn silence_sends_no_audio() {
    let runner = Runner::accepting();

    AndroidRunnerMicrophoneChannel::new(runner.clone()).set("com.example.app", &[], false).await.unwrap();

    assert_eq!(runner.calls(), ["set com.example.app 0 once"]);
}

#[tokio::test]
async fn a_refused_set_sends_no_audio_and_returns_the_reason() {
    let refused = AndroidRunnerMicrophoneResult::new(false, Some("routing_refused".to_owned()));
    let runner = Runner::new(refused.clone(), true);

    let result =
        AndroidRunnerMicrophoneChannel::new(runner.clone()).set("com.example.app", &[0; 4], false).await.unwrap();

    assert_eq!(result, refused);
    assert_eq!(runner.calls(), ["set com.example.app 4 once"]);
}

#[tokio::test]
async fn a_chunk_the_runner_does_not_accept_fails_the_set() {
    let runner = Runner::new(AndroidRunnerMicrophoneResult::new(true, None), false);

    let outcome = AndroidRunnerMicrophoneChannel::new(runner).set("com.example.app", &[0; 4], false).await;

    assert!(outcome.is_err());
}

#[tokio::test]
async fn odd_length_audio_is_refused_before_the_runner_hears_of_it() {
    let runner = Runner::accepting();

    let outcome = AndroidRunnerMicrophoneChannel::new(runner.clone()).set("com.example.app", &[0; 3], false).await;

    assert!(outcome.is_err());
    assert!(runner.calls().is_empty());
}

#[tokio::test]
async fn a_speech_is_asked_for_until_the_device_has_spoken_it() {
    let runner = Runner::accepting();
    runner.state.lock().unwrap().speech =
        vec![AndroidRunnerSpeech::Done(b"RIFF".to_vec()), AndroidRunnerSpeech::Pending];
    let speech = AndroidRunnerSpeechRequest { text: "Hi".to_owned(), ..Default::default() };

    let wav = AndroidRunnerMicrophoneChannel::new(runner.clone()).speak(&speech).await.unwrap();

    assert_eq!(wav, b"RIFF");
    assert_eq!(runner.calls(), ["speak Hi", "read 7", "read 7"]);
}

#[tokio::test]
async fn a_speech_the_device_cannot_speak_says_what_to_change() {
    for (failure, code, field) in [
        (AndroidRunnerSpeechFailure::NoVoice, TrailErrorCode::CapabilityUnavailable, None),
        (AndroidRunnerSpeechFailure::VoiceUnavailable, TrailErrorCode::InvalidArgument, Some("voice")),
        (AndroidRunnerSpeechFailure::LanguageUnavailable, TrailErrorCode::InvalidArgument, Some("language")),
        (AndroidRunnerSpeechFailure::Replaced, TrailErrorCode::Cancelled, None),
    ] {
        let runner = Runner::accepting();
        runner.state.lock().unwrap().speech = vec![AndroidRunnerSpeech::Failed(failure)];
        let error = AndroidRunnerMicrophoneChannel::new(runner)
            .speak(&AndroidRunnerSpeechRequest::default())
            .await
            .unwrap_err();
        assert_eq!(error.code, code, "{failure:?}");
        assert_eq!(error.detail_value("field"), field, "{failure:?}");
    }
}
