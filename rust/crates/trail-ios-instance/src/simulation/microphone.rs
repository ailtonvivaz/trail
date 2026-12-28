use serde_json::Value;
use trail_base::TrailResult;
use trail_instance::{invalid_reply, microphone::Activity};

pub(super) fn activity(value: &Value) -> TrailResult<Activity> {
    let invalid = || invalid_reply("microphone");
    let recording = value["recording"].as_bool().ok_or_else(invalid)?;
    let completed = value["completed"].as_u64().ok_or_else(invalid)?;
    Ok(Activity { recording, completed, max_duration: std::time::Duration::from_secs(60) })
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use serde_json::json;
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
        let state = activity(&json!({"recording":true,"completed":2,"sequence":11})).unwrap();
        assert!(state.recording);
        assert_eq!(state.completed, 2);
        for invalid in
            [json!({"recording":0,"completed":1}), json!({"recording":true}), json!({"recording":false,"completed":-1})]
        {
            assert!(activity(&invalid).is_err());
        }
    }
}
