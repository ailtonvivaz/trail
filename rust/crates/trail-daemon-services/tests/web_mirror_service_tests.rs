//! The web mirror's switch: what is kept, which port it takes and what it says when it has none.

use std::collections::HashSet;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tempfile::TempDir;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{
    WEB_MIRROR_PORT_IN_USE_REASON, WebMirrorIssue, WebMirrorListening, WebMirrorService, WebMirrorSnapshot,
};

const PORT: u16 = WebMirrorService::DEFAULT_PORT;

#[derive(Default)]
struct FakeListener {
    taken: Mutex<HashSet<u16>>,
    open: Mutex<Option<u16>>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[async_trait]
impl WebMirrorListening for FakeListener {
    async fn start(&self, port: u16) -> TrailResult<()> {
        if lock(&self.taken).contains(&port) {
            return Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "The port is taken.")
                .detail("reason", WEB_MIRROR_PORT_IN_USE_REASON));
        }
        *lock(&self.open) = Some(port);
        Ok(())
    }

    async fn stop(&self) {
        *lock(&self.open) = None;
    }

    fn is_listening(&self) -> bool {
        lock(&self.open).is_some()
    }
}

fn service(directory: &Path, taken: &[u16]) -> (Arc<WebMirrorService>, Arc<FakeListener>, Arc<FakeRuntimeClock>) {
    let listener = Arc::new(FakeListener { taken: Mutex::new(taken.iter().copied().collect()), ..Default::default() });
    let clock = Arc::new(FakeRuntimeClock::new(0));
    (WebMirrorService::new(directory, listener.clone(), clock.clone()), listener, clock)
}

fn on(port: u16) -> WebMirrorSnapshot {
    WebMirrorSnapshot { enabled: true, listening: true, port }
}

const OFF: WebMirrorSnapshot = WebMirrorSnapshot { enabled: false, listening: false, port: PORT };

#[tokio::test]
async fn it_is_off_until_a_person_turns_it_on_and_a_restart_brings_it_back() {
    let directory = TempDir::new().unwrap();
    let (first, listener, _clock) = service(directory.path(), &[]);
    first.restore().await;
    assert_eq!(first.snapshot(), OFF);
    assert_eq!(first.snapshot().url(), None);

    let mut changes = first.changes();
    let snapshot = first.set_enabled(true).await.unwrap();
    assert_eq!(snapshot, on(PORT));
    assert_eq!(snapshot.url().as_deref(), Some("http://127.0.0.1:7413/"));
    assert!(changes.next().await.is_some());

    first.stop_listening().await;
    assert!(!listener.is_listening());
    let (restarted, _listener, _clock) = service(directory.path(), &[]);
    restarted.restore().await;
    assert_eq!(restarted.snapshot(), on(PORT));

    assert_eq!(restarted.set_enabled(false).await.unwrap(), OFF);
    let (restarted, listener, _clock) = service(directory.path(), &[]);
    restarted.restore().await;
    assert_eq!(restarted.snapshot(), OFF);
    assert!(!listener.is_listening());
}

#[tokio::test]
async fn turning_it_on_takes_the_next_free_port_and_keeps_it() {
    let directory = TempDir::new().unwrap();
    let (first, _listener, _clock) = service(directory.path(), &[PORT, PORT + 1]);
    assert_eq!(first.set_enabled(true).await.unwrap(), on(PORT + 2));

    let (restarted, _listener, _clock) = service(directory.path(), &[]);
    restarted.restore().await;
    assert_eq!(restarted.snapshot(), on(PORT + 2));
}

#[tokio::test]
async fn with_no_free_port_it_stays_off_and_says_why() {
    let directory = TempDir::new().unwrap();
    let taken: Vec<u16> = (PORT..PORT + WebMirrorService::PORT_ATTEMPTS).collect();
    let (service, _listener, _clock) = service(directory.path(), &taken);

    let error = service.set_enabled(true).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert_eq!(error.detail_value("reason"), Some(WEB_MIRROR_PORT_IN_USE_REASON));
    assert_eq!(service.snapshot(), OFF);
}

#[tokio::test]
async fn a_restart_waits_for_the_same_port_since_open_pages_have_it() {
    let directory = TempDir::new().unwrap();
    service(directory.path(), &[]).0.set_enabled(true).await.unwrap();

    let (restarted, listener, clock) = service(directory.path(), &[PORT]);
    restarted.restore().await;
    let waiting = restarted.snapshot();
    assert_eq!(waiting, WebMirrorSnapshot { listening: false, ..on(PORT) });
    assert_eq!(waiting.issue(), Some(WebMirrorIssue::PortUnavailable));

    let mut changes = restarted.changes();
    lock(&listener.taken).clear();
    let retry = u64::try_from(WebMirrorService::PORT_RETRY.as_nanos()).unwrap();
    clock.advance_to_sleep_until(retry).await;
    assert!(changes.next().await.is_some());
    assert_eq!(restarted.snapshot(), on(PORT));
    assert_eq!(restarted.snapshot().issue(), None);
}

#[tokio::test]
async fn a_failed_manual_start_keeps_waiting_for_the_saved_port() {
    let directory = TempDir::new().unwrap();
    service(directory.path(), &[]).0.set_enabled(true).await.unwrap();

    let taken: Vec<u16> = (PORT..PORT + WebMirrorService::PORT_ATTEMPTS).collect();
    let (restarted, listener, clock) = service(directory.path(), &taken);
    restarted.restore().await;
    clock.wait_for_pending_sleeps(1).await;
    let error = restarted.set_enabled(true).await.unwrap_err();
    assert_eq!(error.detail_value("reason"), Some(WEB_MIRROR_PORT_IN_USE_REASON));

    let mut changes = restarted.changes();
    lock(&listener.taken).remove(&PORT);
    clock.advance_by(u64::try_from(WebMirrorService::PORT_RETRY.as_nanos()).unwrap());
    tokio::time::timeout(std::time::Duration::from_secs(2), changes.next())
        .await
        .expect("the automatic retry did not resume")
        .expect("the web mirror stopped reporting changes");
    assert_eq!(restarted.snapshot(), on(PORT));
}

#[tokio::test]
async fn settings_trail_cannot_read_leave_it_off() {
    for content in ["not json", r#"{"enabled":true,"port":0}"#] {
        let directory = TempDir::new().unwrap();
        std::fs::write(directory.path().join("settings.json"), content).unwrap();
        let (service, listener, _clock) = service(directory.path(), &[]);
        service.restore().await;
        assert_eq!(service.snapshot(), OFF, "{content}");
        assert!(!listener.is_listening());
    }
}
