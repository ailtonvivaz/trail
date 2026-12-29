use crate::support::{FakeAppium, Fixture, Reply};
use std::sync::Arc;
use trail_appium::AppiumHost;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{ContinuousRuntimeClock, DevicePlatform, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceObservedState};
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, SessionAdapter};

const SECOND: u64 = 1_000_000_000;

fn adapter(host: &Arc<AppiumHost>, fixture: &Fixture) -> Arc<dyn SessionAdapter> {
    let namespace = fixture.device.device_id.namespace();
    host.adapters().into_iter().find(|adapter| adapter.namespace() == namespace).unwrap()
}

async fn discovered(adapter: &Arc<dyn SessionAdapter>) -> TrailResult<Vec<DeviceDescriptor>> {
    adapter.discover_devices().await
}

#[tokio::test]
async fn listing_and_reading_a_stopped_device_open_no_session() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    let host = fixture.host(Arc::new(ContinuousRuntimeClock));
    let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration::new("daemon", host.adapters())).unwrap();
    assert!(host.end_leftover_sessions().await.is_empty());

    let listed = runtime.discover_devices().await.devices;
    let states: Vec<_> = listed.iter().map(|device| (device.device_id.clone(), device.observed_state)).collect();
    assert_eq!(states, [(fixture.device.device_id.clone(), DeviceObservedState::Stopped)]);
    let owner = crate::flows::owner("reader");
    let opened = runtime.open_session(&fixture.device.device_id, &owner).await;
    assert_eq!(opened.err().map(|error| error.code), Some(TrailErrorCode::DeviceNotReady));
    fixture.registry.check_server("local").await.unwrap();

    assert_eq!(fake.count("POST", "/session"), 0);
}

#[tokio::test]
async fn a_daemon_that_died_leaves_no_session_after_the_next_one_starts() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    let died = fixture.host(Arc::new(ContinuousRuntimeClock));
    adapter(&died, &fixture).start_device(&fixture.device.device_id).await.unwrap();

    let next = fixture.host(Arc::new(ContinuousRuntimeClock));
    assert!(next.end_leftover_sessions().await.is_empty());
    assert_eq!(fake.count("DELETE", "/session/session-1"), 1);
    assert!(next.end_leftover_sessions().await.is_empty());
    assert_eq!(fake.count("DELETE", "/session/session-1"), 1);
}

#[tokio::test]
async fn a_device_nobody_uses_hears_nothing_until_the_idle_limit_ends_it() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    let clock = Arc::new(FakeRuntimeClock::new(SECOND));
    let host = fixture.host(clock.clone());
    let adapter = adapter(&host, &fixture);
    adapter.start_device(&fixture.device.device_id).await.unwrap();
    let asked = fake.requests().len();

    clock.advance_to_sleep_until(301 * SECOND).await;
    fake.wait_for("DELETE", "/session/session-1", 1).await;

    assert_eq!(fake.requests().len(), asked + 1);
    let device = adapter.resolve_device(&fixture.device.device_id).await.unwrap();
    assert_eq!(device.observed_state, DeviceObservedState::Stopped);
    assert!(device.diagnostic.is_some_and(|diagnostic| diagnostic.message.contains("idle limit")));
}

#[tokio::test]
async fn a_refused_start_leaves_the_device_off_and_nothing_recorded() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    fake.answer("POST", "/session", |_| Some(Reply::Error(500, "session not created", "No device is free.".into())));
    let host = fixture.host(Arc::new(ContinuousRuntimeClock));
    let adapter = adapter(&host, &fixture);

    let error = adapter.start_device(&fixture.device.device_id).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.message.contains("No device is free."), "{}", error.message);
    let devices = discovered(&adapter).await.unwrap();
    assert_eq!(devices[0].observed_state, DeviceObservedState::Stopped);
    assert!(fixture.host(Arc::new(ContinuousRuntimeClock)).end_leftover_sessions().await.is_empty());
    assert_eq!(fake.count("POST", "/session"), 1);
    assert_eq!(fake.count("DELETE", "/session/session-1"), 0);
}

#[tokio::test]
async fn a_start_refusal_that_echoes_the_extra_options_shows_none_of_them() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    let mut device = crate::support::new_device("Grace", DevicePlatform::Ios);
    device.capabilities = serde_json::json!({ "vendor:options": {
        "password": "pw-9",
        "pin": 481516,
        "token": "say\"friend\"",
        "short": "tunnel-of",
        "note": "tunnel-of-ada",
    } })
    .as_object()
    .unwrap()
    .clone();
    let device = fixture.registry.add_device(device).unwrap();
    fake.answer("POST", "/session", |request| {
        Some(Reply::Error(500, "session not created", format!("refused {}", request.body)))
    });
    let host = fixture.host(Arc::new(ContinuousRuntimeClock));
    let adapter = host.adapters().into_iter().find(|a| a.namespace() == device.device_id.namespace()).unwrap();

    let error = adapter.start_device(&device.device_id).await.unwrap_err();

    for private in ["pw-9", "481516", "friend", "-ada", "https://example.com/app.zip"] {
        assert!(!error.message.contains(private), "{}", error.message);
    }
}

#[tokio::test]
async fn a_server_that_refuses_to_end_a_session_does_not_hold_the_stop() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    let host = fixture.host(Arc::new(FakeRuntimeClock::new(SECOND)));
    let adapter = adapter(&host, &fixture);
    let device_id = &fixture.device.device_id;
    adapter.start_device(device_id).await.unwrap();
    let removed_while_on = host.remove_device(device_id).map(drop).map_err(|error| error.code);
    fake.answer("DELETE", "/session/session-1", |_| Some(Reply::Error(401, "unauthorized", "no".into())));

    let stopped = adapter.stop_device(device_id).await.map(drop).map_err(|error| error.code);

    assert_eq!(removed_while_on, Err(TrailErrorCode::InvalidArgument));
    assert_eq!(stopped, Err(TrailErrorCode::Unauthenticated));
    // Still recorded, so the next daemon tries again.
    let next = fixture.host(Arc::new(FakeRuntimeClock::new(SECOND)));
    assert_eq!(next.end_leftover_sessions().await.len(), 1);
    assert_eq!(fake.count("DELETE", "/session/session-1"), 2);
    host.remove_device(device_id).unwrap();
}

#[tokio::test]
async fn a_start_with_no_answer_is_not_asked_again_before_the_idle_limit() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    fake.answer("POST", "/session", |_| Some(Reply::Hangup));
    let clock = Arc::new(FakeRuntimeClock::new(SECOND));
    let host = fixture.host(clock.clone());
    let adapter = adapter(&host, &fixture);

    adapter.start_device(&fixture.device.device_id).await.unwrap_err();
    let again = adapter.start_device(&fixture.device.device_id).await.unwrap_err();
    assert_eq!(again.code, TrailErrorCode::DeviceNotReady);
    assert_eq!(fake.count("POST", "/session"), 1);

    clock.advance_to(400 * SECOND);
    adapter.start_device(&fixture.device.device_id).await.unwrap_err();
    assert_eq!(fake.count("POST", "/session"), 2);
}

#[tokio::test]
async fn a_daemon_that_stops_ends_every_open_session() {
    let fake = FakeAppium::start(true).await;
    let fixture = Fixture::new(&fake, DevicePlatform::Ios);
    let host = fixture.host(Arc::new(FakeRuntimeClock::new(SECOND)));
    adapter(&host, &fixture).start_device(&fixture.device.device_id).await.unwrap();

    let failures = host.end_all_sessions().await;

    assert_eq!(failures, []);
    assert_eq!(fake.count("DELETE", "/session/session-1"), 1);
    assert_eq!(host.status(&fixture.device.device_id), None);
}
