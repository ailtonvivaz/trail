#![cfg(any(target_os = "macos", target_os = "linux"))]

mod support;

use std::io::Cursor;
use std::sync::Arc;

use plist::{Dictionary, Value};
use support::FakeServices;
use trail_ios_device_contracts::{
    IosDeviceConfigurationActions as Actions, IosDeviceServiceFailure, IosDeviceServiceName, IosDeviceServices,
};

fn answer(key: &str, enabled: bool) -> Vec<u8> {
    let mut inner = Dictionary::new();
    inner.insert("enabled".into(), Value::Boolean(enabled));
    let mut root = Dictionary::new();
    root.insert(key.into(), Value::Dictionary(inner));
    Actions::encode(root).unwrap()
}

fn enabled(data: &[u8], key: &str) -> Option<bool> {
    let value = Value::from_reader(Cursor::new(data)).unwrap();
    value.as_dictionary()?.get(key)?.as_dictionary()?.get("enabled")?.as_boolean()
}

fn fake() -> (Arc<FakeServices>, Arc<dyn IosDeviceServices>) {
    let fake = Arc::new(FakeServices::default());
    (fake.clone(), fake)
}

#[tokio::test]
async fn getters_read_the_enabled_flag_of_the_configuration_action() {
    let (fake, services) = fake();
    fake.0.lock().unwrap().answer = answer("increaseContrast", true);
    assert_eq!(Actions::increase_contrast(&services).await, Ok(true));
    fake.0.lock().unwrap().answer = answer("voiceOverConfiguration", false);
    assert_eq!(Actions::voice_over_enabled(&services).await, Ok(false));
    let state = fake.0.lock().unwrap();
    let actions: Vec<_> = state.calls.iter().map(|call| call.action.as_deref().unwrap()).collect();
    assert_eq!(
        actions,
        ["com.apple.coredevice.action.getdeviceincreasecontrast", "com.apple.coredevice.action.getvoiceover"]
    );
    assert!(
        state
            .calls
            .iter()
            .all(|call| call.service == IosDeviceServiceName::CONFIGURATION && call.feature.is_none())
    );
}

#[tokio::test]
async fn setters_send_the_same_shape_under_the_setter_action() {
    let (fake, services) = fake();
    Actions::set_increase_contrast(true, &services).await.unwrap();
    Actions::set_voice_over(false, &services).await.unwrap();
    let state = fake.0.lock().unwrap();
    let actions: Vec<_> = state.calls.iter().map(|call| call.action.as_deref().unwrap()).collect();
    assert_eq!(
        actions,
        ["com.apple.coredevice.action.setdeviceincreasecontrast", "com.apple.coredevice.action.setvoiceover"]
    );
    assert_eq!(enabled(&state.calls[0].input, "increaseContrast"), Some(true));
    assert_eq!(enabled(&state.calls[1].input, "voiceOverConfiguration"), Some(false));
}

#[tokio::test]
async fn an_answer_in_the_wrong_shape_is_a_failure_not_a_default() {
    let (fake, services) = fake();
    fake.0.lock().unwrap().answer = answer("other", true);
    assert!(Actions::voice_over_enabled(&services).await.is_err());
}

#[tokio::test]
async fn the_failure_of_the_device_maps_through_unchanged() {
    let (fake, services) = fake();
    fake.0.lock().unwrap().failure = Some(IosDeviceServiceFailure::Refused("no".into()));
    assert_eq!(
        Actions::increase_contrast(&services).await,
        Err(IosDeviceServiceFailure::Refused("no".into()))
    );
}
