use super::{Inner, invalid_reply, uncertain};
use serde_json::{Value, json};
use std::sync::Arc;
use trail_base::TrailResult;
use trail_instance::microphone::{Activity, Input};

const BYTES_PER_SECOND: usize = 48_000 * 2;
const LONGEST_RECORDING: std::time::Duration = std::time::Duration::from_secs(60);

pub(super) fn activity(value: &Value) -> TrailResult<Activity> {
    let invalid = || invalid_reply("microphone");
    let recording = value["recording"].as_bool().ok_or_else(invalid)?;
    let completed = value["completed"].as_u64().ok_or_else(invalid)?;
    Ok(Activity { recording, completed, max_duration: LONGEST_RECORDING })
}

/// A mono 16-bit WAV at 48 kHz. Every recording starts at the clip's first sample and ends within
/// a minute, so what comes later is never heard and would only exceed the engine's file limit.
fn wav(pcm: &[u8]) -> Vec<u8> {
    let heard = (LONGEST_RECORDING.as_secs() as usize + 1) * BYTES_PER_SECOND;
    let pcm = &pcm[..pcm.len().min(heard) & !1];
    let length = pcm.len() as u32;
    let mut file = Vec::with_capacity(44 + pcm.len());
    file.extend_from_slice(b"RIFF");
    file.extend_from_slice(&(36 + length).to_le_bytes());
    file.extend_from_slice(b"WAVEfmt ");
    file.extend_from_slice(&16_u32.to_le_bytes());
    file.extend_from_slice(&1_u16.to_le_bytes());
    file.extend_from_slice(&1_u16.to_le_bytes());
    file.extend_from_slice(&48_000_u32.to_le_bytes());
    file.extend_from_slice(&(BYTES_PER_SECOND as u32).to_le_bytes());
    file.extend_from_slice(&2_u16.to_le_bytes());
    file.extend_from_slice(&16_u16.to_le_bytes());
    file.extend_from_slice(b"data");
    file.extend_from_slice(&length.to_le_bytes());
    file.extend_from_slice(pcm);
    file
}

pub(super) async fn play(inner: &Arc<Inner>, input: &Input) -> TrailResult<()> {
    let source = match input {
        Input::TestSignal => "tone",
        Input::Silence => "silence",
        Input::Clip { .. } => "wav",
    };
    if let Input::Clip { pcm, repeat } = input {
        let args = json!({"source":source,"repeat":repeat});
        crate::handoff::send(inner, "microphone_source", args, wav(pcm)).await?;
    } else {
        inner.mutate("microphone_source", json!({"source":source})).await?;
    }
    if inner.read("microphone").await?["source"] != source {
        return Err(uncertain());
    }
    Ok(())
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use trail_instance::Feature;

    #[test]
    fn recording_requires_an_offline_test_signal_and_a_typed_observation() {
        let hello = json!({"can_drive":true,"offline":true,"synthetic_microphone":true,
            "fidelity":{"microphone":"simulated"},"commands":["microphone"]});
        let advertised = |hello: &Value| super::super::features(hello).contains(&Feature::Microphone);
        assert!(advertised(&hello));
        for field in ["can_drive", "offline", "synthetic_microphone", "fidelity", "commands"] {
            let mut target = hello.clone();
            target[field] = Value::Null;
            assert!(!advertised(&target));
        }
        let sources = |hello: &Value| super::super::features(hello).contains(&Feature::MicrophoneSource);
        assert!(!sources(&hello));
        let mut playing = hello.clone();
        playing["supports_microphone_wav"] = true.into();
        assert!(!sources(&playing));
        playing["commands"] = json!(["microphone", "microphone_source"]);
        assert!(sources(&playing));
        let state = activity(&json!({"recording":true,"completed":2,"sequence":11})).unwrap();
        assert!(state.recording);
        assert_eq!(state.completed, 2);
        for invalid in
            [json!({"recording":0,"completed":1}), json!({"recording":true}), json!({"recording":false,"completed":-1})]
        {
            assert!(activity(&invalid).is_err());
        }
    }

    #[test]
    fn a_long_clip_keeps_everything_one_recording_can_hear_within_the_engines_file_limit() {
        let short = wav(&[1, 2, 3, 4]);
        assert_eq!((short.len(), &short[..4], &short[40..]), (48, &b"RIFF"[..], &[4, 0, 0, 0, 1, 2, 3, 4][..]));
        assert_eq!(short[4..8], 40_u32.to_le_bytes());
        let long = wav(&vec![7; 300 * BYTES_PER_SECOND]);
        assert!(long.len() > 60 * BYTES_PER_SECOND && long.len() < 8 * 1024 * 1024);
        assert_eq!(long[40..44], u32::try_from(long.len() - 44).unwrap().to_le_bytes());
    }
}
