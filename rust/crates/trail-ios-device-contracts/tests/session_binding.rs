#![cfg(any(target_os = "macos", target_os = "linux", windows))]

use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use futures_util::FutureExt;
use trail_base::{TrailError, TrailErrorCode};
use trail_ios_device_contracts::{IosDeviceExpectedExits, IosDeviceSessionBinding};
use trail_runtime::{ConfirmableEffect, ConfirmationRequest, SessionConnectionContext};

fn request() -> ConfirmationRequest {
    ConfirmationRequest::new(ConfirmableEffect::APPLICATION_UNINSTALL, "Uninstalls com.example.app")
}

#[tokio::test]
async fn unbound_the_policy_fails_closed() {
    let policy = IosDeviceSessionBinding::new().policy(Arc::new(IosDeviceExpectedExits::default()));
    assert!(!(policy.is_under_test)("com.example.app".into()).await);
    assert!((policy.confirm)(request()).await.is_err());
}

#[tokio::test]
async fn bound_the_app_under_test_is_the_selected_application() {
    let binding = IosDeviceSessionBinding::new();
    binding.bind(SessionConnectionContext::new(
        Arc::new(|| async { Some("com.example.app".to_owned()) }.boxed()),
        Arc::new(|_: ConfirmationRequest| async { Ok::<(), TrailError>(()) }.boxed()),
    ));
    let policy = binding.policy(Arc::new(IosDeviceExpectedExits::default()));
    assert!((policy.is_under_test)("com.example.app".into()).await);
    assert!(!(policy.is_under_test)("com.other.app".into()).await);
}

#[tokio::test]
async fn bound_confirmation_goes_through_the_session() {
    let asked = Arc::new(Mutex::new(Vec::new()));
    let binding = IosDeviceSessionBinding::new();
    let recorded = asked.clone();
    binding.bind(SessionConnectionContext::new(
        Arc::new(|| async { None::<String> }.boxed()),
        Arc::new(move |request: ConfirmationRequest| {
            recorded.lock().unwrap().push(request.effect.clone());
            async move { Err::<(), _>(request.required_error()) }.boxed()
        }),
    ));
    let policy = binding.policy(Arc::new(IosDeviceExpectedExits::default()));
    let error = (policy.confirm)(request()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(*asked.lock().unwrap(), [ConfirmableEffect::APPLICATION_UNINSTALL]);
}

#[tokio::test]
async fn will_terminate_marks_the_exit_for_a_bounded_window() {
    let start = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000);
    let exits = Arc::new(IosDeviceExpectedExits::new(Arc::new(move || start)));
    let policy = IosDeviceSessionBinding::new().policy(exits.clone());
    let soon = start + Duration::from_secs(5);
    assert!(!exits.covers("com.example.app", None, start));
    (policy.will_terminate)("com.example.app".into()).await;
    assert!(exits.covers("com.example.app", None, soon));
    assert!(exits.covers("com.example.app", Some(start - Duration::from_secs(60)), soon));
    assert!(!exits.covers("com.other.app", None, soon));
    assert!(!exits.covers("com.example.app", None, start + IosDeviceExpectedExits::WINDOW + Duration::from_secs(1)));
    // The process the request opened, not the one it ended.
    assert!(!exits.covers("com.example.app", Some(start + Duration::from_secs(1)), soon));
}
