//! Device ownership among the Trails on a host: each registry stands for one Trail's process.

use std::collections::{BTreeSet, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use trail_base::{DeviceId, DeviceNamespace, OwnedTask, TrailError, TrailErrorCode};
use trail_daemon_services::{FileDeviceOwnershipRegistry, FileDeviceOwnershipRegistryConfiguration};
use trail_device::{DeviceOwnership, DeviceOwnershipRegistry as _, DeviceReleasePhase};

const SIMULATOR: &str = "ios-simulator:4C6A71AA-C208-467E-88F1-306E0BF46F65";
const FILES: &str = "ios-simulator_4C6A71AA-C208-467E-88F1-306E0BF46F65";
const PHONE: &str = "ios-device:00008150-001A2B3C4D5E6F70";

const SECOND: u64 = 1_000_000_000;
const MILLISECOND: u64 = 1_000_000;

type Held = Arc<Mutex<Option<Box<dyn DeviceOwnership>>>>;

fn device(id: &str) -> DeviceId {
    DeviceId::parse(id).unwrap()
}

/// The data folder of one Trail, as this system writes an absolute path.
fn home(name: &str) -> String {
    std::path::absolute(format!("/homes/{name}")).unwrap().to_string_lossy().into_owned()
}

fn configured(
    folder: &Path,
    pid: i32,
    home: &str,
    change: impl FnOnce(&mut FileDeviceOwnershipRegistryConfiguration),
) -> Arc<FileDeviceOwnershipRegistry> {
    let mut configuration = FileDeviceOwnershipRegistryConfiguration::new(folder.to_owned(), home.into());
    configuration.executable = Some(format!("/w/{home}/traild").into());
    configuration.build_identity = Some("uuid:this-build".to_owned());
    configuration.process_id = pid;
    configuration.process_is_alive = Arc::new(|_| true);
    change(&mut configuration);
    Arc::new(FileDeviceOwnershipRegistry::new(configuration))
}

fn trail(folder: &Path, pid: i32, home: &str) -> Arc<FileDeviceOwnershipRegistry> {
    configured(folder, pid, home, |_| {})
}

fn holder_home(registry: &FileDeviceOwnershipRegistry, device: &DeviceId) -> Option<String> {
    registry.foreign_holder(device).map(|holder| holder.data_home)
}

fn refusal(registry: &FileDeviceOwnershipRegistry, device: &DeviceId) -> TrailError {
    registry.acquire(device).err().expect("the device is refused")
}

fn held(ownership: Box<dyn DeviceOwnership>) -> Held {
    Arc::new(Mutex::new(Some(ownership)))
}

fn let_go(held: &Held) {
    if let Some(ownership) = held.lock().unwrap().take() {
        ownership.release();
    }
}

async fn wait_until(what: &str, condition: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !condition() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

#[tokio::test]
async fn a_device_another_trail_drives_is_in_use_and_free_once_it_lets_go() {
    let folder = tempfile::tempdir().unwrap();
    let (first, second) =
        (trail(folder.path(), 101, home("first").as_str()), trail(folder.path(), 202, home("second").as_str()));
    let device = device(SIMULATOR);

    let ownership = first.acquire(&device).unwrap();
    assert_eq!(first.foreign_holder(&device), None);
    assert_eq!(holder_home(&second, &device).as_deref(), Some(home("first").as_str()));
    let refused = refusal(&second, &device);
    assert_eq!(refused.code, TrailErrorCode::DeviceInUse);
    assert_eq!(refused.detail_value("holderDataHome"), Some(home("first").as_str()));
    assert_eq!(refused.detail_value("holderProcessId"), Some("101"));

    ownership.release();
    assert_eq!(second.foreign_holder(&device), None);
    second.acquire(&device).unwrap().release();
}

#[tokio::test]
async fn an_ownership_that_is_dropped_lets_the_device_go() {
    let folder = tempfile::tempdir().unwrap();
    let (first, second) =
        (trail(folder.path(), 101, home("first").as_str()), trail(folder.path(), 202, home("second").as_str()));
    let device = device(SIMULATOR);
    drop(first.acquire(&device).unwrap());
    assert_eq!(second.foreign_holder(&device), None);
    assert!(!folder.path().join(format!("{FILES}.holder.json")).exists());
}

#[tokio::test]
async fn another_trails_android_device_is_seen_by_namespace_and_this_trails_own_is_not() {
    let folder = tempfile::tempdir().unwrap();
    let (first, second) =
        (trail(folder.path(), 101, home("first").as_str()), trail(folder.path(), 202, home("second").as_str()));
    let android = [DeviceNamespace::AndroidDevice, DeviceNamespace::AndroidEmulator];

    let simulator = first.acquire(&device(SIMULATOR)).unwrap();
    assert!(!second.another_trail_holds_device(&android));
    let phone = first.acquire(&device("android-device:TESTSERIAL01")).unwrap();
    assert!(second.another_trail_holds_device(&android));
    assert!(!first.another_trail_holds_device(&android));
    phone.release();
    assert!(!second.another_trail_holds_device(&android));
    simulator.release();
}

#[tokio::test]
async fn taking_over_makes_the_holder_let_go_and_keeps_the_device_for_who_asked() {
    let folder = tempfile::tempdir().unwrap();
    let (holder, asker) =
        (trail(folder.path(), 101, home("holder").as_str()), trail(folder.path(), 202, home("asker").as_str()));
    let device = device(SIMULATOR);
    let ownership = held(holder.acquire(&device).unwrap());
    let asked = Arc::new(Mutex::new(Vec::new()));
    let (seen, going) = (asked.clone(), ownership.clone());
    holder.watch_release_requests(Arc::new(move |_, requester| {
        seen.lock().unwrap().push(requester.data_home);
        let_go(&going);
        Box::pin(async {})
    }));

    let previous = asker.request_release(&device, 10 * SECOND).await.unwrap();
    assert_eq!(previous.map(|holder| holder.data_home).as_deref(), Some(home("holder").as_str()));
    assert_eq!(*asked.lock().unwrap(), [home("asker").as_str()]);

    // The holder's clients reconnect before the asker opens its Session: still in use.
    let refused = refusal(&holder, &device);
    assert_eq!(refused.message, concat!("Another Trail on ", trail_base::this_host!(), " is taking this device over."));
    assert_eq!(holder_home(&holder, &device).as_deref(), Some(home("asker").as_str()));

    let mine = asker.acquire(&device).unwrap();
    assert!(!folder.path().join(format!("{FILES}.release.json")).exists());
    mine.release();
    holder.stop_watching();
}

#[tokio::test]
async fn asking_for_a_free_device_asks_nobody() {
    let folder = tempfile::tempdir().unwrap();
    let asker = trail(folder.path(), 202, home("asker").as_str());
    assert_eq!(asker.request_release(&device(SIMULATOR), SECOND).await, Ok(None));
}

#[tokio::test]
async fn a_holder_that_never_answers_fails_the_take_over_fast_and_withdraws_the_request() {
    let folder = tempfile::tempdir().unwrap();
    let holder = trail(folder.path(), 101, home("holder").as_str());
    let asker = configured(folder.path(), 202, home("asker").as_str(), |configuration| {
        configuration.acknowledgement_timeout = Duration::from_millis(100);
    });
    let device = device(SIMULATOR);
    let ownership = holder.acquire(&device).unwrap();

    let started = Instant::now();
    let failure = asker.request_release(&device, 10 * SECOND).await.unwrap_err();
    assert_eq!(failure.code, TrailErrorCode::Timeout);
    assert!(failure.retryable);
    assert_eq!(failure.detail_value("reason"), Some("holder_unresponsive"));
    assert_eq!(failure.detail_value("holderDataHome"), Some(home("holder").as_str()));
    assert_eq!(failure.detail_value("holderProcessId"), Some("101"));
    assert_eq!(failure.detail_value("holderExecutable"), Some(format!("/w/{}/traild", home("holder")).as_str()));
    assert_eq!(failure.detail_value("holderPhase"), None);
    assert_eq!(
        failure.detail_value("remediation"),
        Some(
            format!(
                "Quit the other Trail (data folder {0}) or stop its daemon with \
                 `TRAIL_HOME='{0}' trail daemon stop`, then take the device over again.",
                home("holder")
            )
            .as_str()
        )
    );
    assert!(started.elapsed() < Duration::from_secs(5));
    assert_eq!(holder.foreign_holder(&device), None);
    ownership.release();
}

#[tokio::test]
async fn the_command_to_stop_the_holder_works_with_a_quote_in_its_folder() {
    let folder = tempfile::tempdir().unwrap();
    let holder = trail(folder.path(), 101, home("ada's trail").as_str());
    let asker = trail(folder.path(), 202, home("asker").as_str());
    let device = device(SIMULATOR);
    let ownership = holder.acquire(&device).unwrap();

    let hint = FileDeviceOwnershipRegistry::remediation(&asker.foreign_holder(&device).unwrap());
    let quoted = home("ada'\\''s trail");
    assert!(hint.contains(&format!("`TRAIL_HOME='{quoted}' trail daemon stop`")), "{hint}");
    ownership.release();
}

#[tokio::test]
async fn a_holder_of_another_build_gets_the_whole_wait_to_let_go() {
    let folder = tempfile::tempdir().unwrap();
    let holder = configured(folder.path(), 101, home("holder").as_str(), |configuration| {
        configuration.build_identity = Some("uuid:older-build".to_owned());
    });
    let asker = configured(folder.path(), 202, home("asker").as_str(), |configuration| {
        configuration.acknowledgement_timeout = Duration::from_millis(50);
    });
    let device = device(SIMULATOR);
    let ownership = held(holder.acquire(&device).unwrap());
    // An older holder: lets go after a while (six acknowledgement windows), never writes an answer.
    let going = ownership.clone();
    let _letting_go = OwnedTask::spawn(async move {
        tokio::time::sleep(Duration::from_millis(300)).await;
        let_go(&going);
    });

    let previous = asker.request_release(&device, 5 * SECOND).await.unwrap();
    assert_eq!(previous.map(|holder| holder.data_home).as_deref(), Some(home("holder").as_str()));
}

#[tokio::test]
async fn a_holder_that_answers_but_keeps_the_device_says_where_it_is() {
    let folder = tempfile::tempdir().unwrap();
    let (holder, asker) =
        (trail(folder.path(), 101, home("holder").as_str()), trail(folder.path(), 202, home("asker").as_str()));
    let device = device(SIMULATOR);
    let ownership = holder.acquire(&device).unwrap();
    let reporting = holder.clone();
    holder.watch_release_requests(Arc::new(move |device_id, _| {
        reporting.report_release_phase(&device_id, DeviceReleasePhase::Recovering);
        Box::pin(async {})
    }));

    let failure = asker.request_release(&device, SECOND).await.unwrap_err();
    assert_eq!(failure.code, TrailErrorCode::Timeout);
    assert_eq!(failure.detail_value("reason"), Some("holder_still_releasing"));
    assert_eq!(failure.detail_value("holderPhase"), Some("recovering"));
    assert_eq!(holder.foreign_holder(&device), None);
    holder.stop_watching();
    ownership.release();
}

#[tokio::test]
async fn a_holder_whose_first_answer_could_not_let_go_is_asked_again() {
    let folder = tempfile::tempdir().unwrap();
    let (holder, asker) =
        (trail(folder.path(), 101, home("holder").as_str()), trail(folder.path(), 202, home("asker").as_str()));
    let device = device(SIMULATOR);
    let ownership = held(holder.acquire(&device).unwrap());
    let calls = Arc::new(AtomicUsize::new(0));
    let (counted, going, reporting) = (calls.clone(), ownership.clone(), holder.clone());
    holder.watch_release_requests(Arc::new(move |device_id, _| {
        // The Session is still ending on the first call; the device goes on the second.
        if counted.fetch_add(1, Ordering::SeqCst) == 0 {
            reporting.report_release_phase(&device_id, DeviceReleasePhase::Retiring);
        } else {
            let_go(&going);
        }
        Box::pin(async {})
    }));

    let previous = asker.request_release(&device, 10 * SECOND).await.unwrap();
    assert_eq!(previous.map(|holder| holder.data_home).as_deref(), Some(home("holder").as_str()));
    assert!(calls.load(Ordering::SeqCst) >= 2);
    assert!(!folder.path().join(format!("{FILES}.release-ack.json")).exists());
    holder.stop_watching();
}

#[tokio::test]
async fn a_request_from_a_trail_that_is_gone_reserves_nothing() {
    let folder = tempfile::tempdir().unwrap();
    let alive = Arc::new(Mutex::new(HashSet::from([101, 202])));
    let of_this_host = |pid, home| {
        let alive = alive.clone();
        configured(folder.path(), pid, home, move |configuration| {
            configuration.process_is_alive = Arc::new(move |pid| alive.lock().unwrap().contains(&pid));
        })
    };
    let (holder, asker) = (of_this_host(101, home("holder").as_str()), of_this_host(202, home("asker").as_str()));
    let device = device(SIMULATOR);

    let ownership = holder.acquire(&device).unwrap();
    assert!(asker.request_release(&device, 100 * MILLISECOND).await.is_err());
    // Put a request back by hand, as the Swift daemon writes it, and let its Trail die.
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis();
    let asker_home = serde_json::json!(home("asker"));
    let request = format!(
        r#"{{"requester":{{"processID":202,"dataHome":{asker_home},"sinceMilliseconds":0}},"requestedAtMilliseconds":{now}}}"#
    );
    std::fs::write(folder.path().join(format!("{FILES}.release.json")), request).unwrap();
    assert_eq!(holder_home(&holder, &device).as_deref(), Some(home("asker").as_str()));
    alive.lock().unwrap().remove(&202);
    ownership.release();

    holder.acquire(&device).unwrap().release();
}

#[tokio::test]
async fn a_request_is_seen_from_the_folders_events_not_from_an_interval() {
    let folder = tempfile::tempdir().unwrap();
    let (holder, asker) =
        (trail(folder.path(), 101, home("holder").as_str()), trail(folder.path(), 202, home("asker").as_str()));
    let device = device(SIMULATOR);
    let ownership = held(holder.acquire(&device).unwrap());
    let going = ownership.clone();
    holder.watch_release_requests(Arc::new(move |_, _| {
        let_go(&going);
        Box::pin(async {})
    }));

    // The holder's idle interval is the safety net (30 s): only the folder's event wakes it in time.
    let started = Instant::now();
    let previous = asker.request_release(&device, 10 * SECOND).await.unwrap();
    assert_eq!(previous.map(|holder| holder.data_home).as_deref(), Some(home("holder").as_str()));
    assert!(started.elapsed() < Duration::from_secs(5));
    holder.stop_watching();
}

#[tokio::test]
async fn the_watch_follows_the_folder_that_came_back() {
    let root = tempfile::tempdir().unwrap();
    let folder = root.path().join("owners");
    let (observer, other) =
        (trail(&folder, 101, home("observer").as_str()), trail(&folder, 202, home("other").as_str()));
    let device = device(SIMULATOR);
    let mut changes = observer.holder_changes();
    assert_eq!(changes.next().await, Some(()));
    std::fs::rename(&folder, root.path().join("moved")).unwrap();
    let patience = Duration::from_secs(5);
    assert_eq!(tokio::time::timeout(patience, changes.next()).await, Ok(Some(())));

    let ownership = other.acquire(&device).unwrap();
    assert_eq!(tokio::time::timeout(patience, changes.next()).await, Ok(Some(())));
    assert_eq!(holder_home(&observer, &device).as_deref(), Some(home("other").as_str()));
    ownership.release();
}

#[tokio::test]
async fn who_holds_a_device_is_signalled_when_another_trail_takes_it_or_lets_it_go() {
    let folder = tempfile::tempdir().unwrap();
    let (observer, other) =
        (trail(folder.path(), 101, home("observer").as_str()), trail(folder.path(), 202, home("other").as_str()));
    let device = device(SIMULATOR);
    let signals = Arc::new(AtomicUsize::new(0));
    let (counted, mut changes) = (signals.clone(), observer.holder_changes());
    let _consumer = OwnedTask::spawn(async move {
        while changes.next().await.is_some() {
            counted.fetch_add(1, Ordering::SeqCst);
        }
    });
    let count = || signals.load(Ordering::SeqCst);
    wait_until("the first signal", || count() >= 1).await;

    let before_take = count();
    let ownership = other.acquire(&device).unwrap();
    wait_until("the take", || count() > before_take).await;
    assert_eq!(holder_home(&observer, &device).as_deref(), Some(home("other").as_str()));

    let before_release = count();
    ownership.release();
    wait_until("the release", || count() > before_release && observer.foreign_holder(&device).is_none()).await;
}

#[tokio::test]
async fn a_heartbeat_excludes_only_other_heartbeats_and_outlives_its_own_session() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let folder = tempfile::tempdir().unwrap();
    let (first, second) =
        (trail(folder.path(), 101, home("first").as_str()), trail(folder.path(), 202, home("second").as_str()));
    let phone = device(PHONE);

    let heartbeat = first.acquire_heartbeat(&phone).unwrap();
    assert_eq!(first.foreign_holder(&phone), None);
    assert_eq!(second.foreign_holder(&phone), None);
    assert!(!second.another_trail_holds_device(&[DeviceNamespace::IosDevice]));
    assert!(second.acquire_heartbeat(&phone).is_none());
    // Holding only a heartbeat does not own the device.
    let mut owned = first.owned_devices();
    assert_eq!(owned.next().await, Some(BTreeSet::new()));

    // The same Trail opens a Session while it holds the heartbeat; the heartbeat outlives it.
    let session = first.acquire(&phone).unwrap();
    assert_eq!(owned.next().await, Some(BTreeSet::from([phone.clone()])));
    assert!(second.another_trail_holds_device(&[DeviceNamespace::IosDevice]));
    assert_eq!(holder_home(&second, &phone).as_deref(), Some(home("first").as_str()));
    assert_eq!(refusal(&second, &phone).code, TrailErrorCode::DeviceInUse);
    assert!(second.acquire_heartbeat(&phone).is_none());
    session.release();
    assert_eq!(second.foreign_holder(&phone), None);
    assert!(second.acquire_heartbeat(&phone).is_none());

    heartbeat.release();
    assert_eq!(second.foreign_holder(&phone), None);
    second.acquire_heartbeat(&phone).unwrap().release();
}

#[tokio::test]
async fn a_session_blocks_another_trails_heartbeat() {
    let folder = tempfile::tempdir().unwrap();
    let (first, second) =
        (trail(folder.path(), 101, home("first").as_str()), trail(folder.path(), 202, home("second").as_str()));
    let phone = device(PHONE);
    let session = first.acquire(&phone).unwrap();
    assert_eq!(refusal(&second, &phone).code, TrailErrorCode::DeviceInUse);
    assert!(second.acquire_heartbeat(&phone).is_none());
    session.release();
    second.acquire_heartbeat(&phone).unwrap().release();
}

#[tokio::test]
async fn taking_over_a_device_held_only_by_a_heartbeat_surrenders_the_heartbeat() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let folder = tempfile::tempdir().unwrap();
    let (holder, asker) =
        (trail(folder.path(), 101, home("holder").as_str()), trail(folder.path(), 202, home("asker").as_str()));
    let phone = device(PHONE);
    let heartbeat = held(holder.acquire_heartbeat(&phone).unwrap());
    let surrendered = Arc::new(Mutex::new(Vec::new()));
    let (seen, going) = (surrendered.clone(), heartbeat.clone());
    holder.watch_heartbeat_release_requests(Arc::new(move |device_id, requested| {
        assert!(requested());
        seen.lock().unwrap().push(device_id);
        let_go(&going);
    }));

    let previous = asker.request_release(&phone, 10 * SECOND).await.unwrap();
    assert_eq!(previous.map(|holder| holder.data_home).as_deref(), Some(home("holder").as_str()));
    assert_eq!(*surrendered.lock().unwrap(), std::slice::from_ref(&phone));

    // While the reservation stands, the previous holder cannot grab the heartbeat back; the asker can.
    assert!(holder.acquire_heartbeat(&phone).is_none());
    let taken = asker.acquire_heartbeat(&phone).unwrap();
    assert_eq!(refusal(&holder, &phone).code, TrailErrorCode::DeviceInUse);
    let session = asker.acquire(&phone).unwrap();
    assert_eq!(refusal(&holder, &phone).code, TrailErrorCode::DeviceInUse);
    session.release();
    assert_eq!(holder.foreign_holder(&phone), None);
    holder.acquire(&phone).unwrap().release();
    taken.release();
    holder.stop_watching();
}

#[tokio::test]
async fn a_takeover_finishes_when_discovery_already_holds_the_requesters_heartbeat() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let folder = tempfile::tempdir().unwrap();
    let holder = trail(folder.path(), 101, &home("holder"));
    let asker = trail(folder.path(), 202, &home("asker"));
    let phone = device(PHONE);
    let previous = holder.acquire_heartbeat(&phone).unwrap();
    let previous_session = holder.acquire(&phone).unwrap();
    let takeover = asker.request_release(&phone, 5 * SECOND);
    tokio::pin!(takeover);
    assert!(futures_util::poll!(&mut takeover).is_pending());

    // Discovery wins the lease before the takeover checks the locks again.
    previous.release();
    previous_session.release();
    let heartbeat = asker.acquire_heartbeat(&phone).unwrap();
    assert_eq!(takeover.await.unwrap().unwrap().process_id, 101);
    assert_eq!(refusal(&holder, &phone).code, TrailErrorCode::DeviceInUse);
    let session = asker.acquire(&phone).unwrap();
    assert_eq!(refusal(&holder, &phone).code, TrailErrorCode::DeviceInUse);
    session.release();
    assert_eq!(holder.foreign_holder(&phone), None);
    holder.acquire(&phone).unwrap().release();
    heartbeat.release();
}

#[tokio::test]
async fn opening_a_session_surrenders_only_the_other_trails_heartbeat() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let folder = tempfile::tempdir().unwrap();
    let (holder, asker) =
        (trail(folder.path(), 101, home("holder").as_str()), trail(folder.path(), 202, home("asker").as_str()));
    let phone = device(PHONE);
    let heartbeat = held(holder.acquire_heartbeat(&phone).unwrap());
    let surrendered = Arc::new(Mutex::new(Vec::new()));
    let (seen, going) = (surrendered.clone(), heartbeat.clone());
    holder.watch_heartbeat_release_requests(Arc::new(move |device_id, requested| {
        assert!(requested());
        seen.lock().unwrap().push(device_id);
        let_go(&going);
    }));

    let session = asker.acquire(&phone).unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        let mut changes = asker.holder_changes();
        while heartbeat.lock().unwrap().is_some() {
            changes.next().await.unwrap();
        }
    })
    .await
    .expect("the heartbeat to yield");
    assert_eq!(*surrendered.lock().unwrap(), std::slice::from_ref(&phone));

    assert_eq!(holder_home(&holder, &phone).as_deref(), Some(home("asker").as_str()));
    assert_eq!(refusal(&holder, &phone).code, TrailErrorCode::DeviceInUse);
    assert!(holder.acquire_heartbeat(&phone).is_none());
    let taken = asker.acquire_heartbeat(&phone).unwrap();
    taken.release();
    session.release();
    holder.acquire_heartbeat(&phone).unwrap().release();
    holder.stop_watching();
}

#[tokio::test]
async fn a_withdrawn_heartbeat_request_cannot_disconnect_a_new_local_session() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let folder = tempfile::tempdir().unwrap();
    let holder = trail(folder.path(), 101, &home("holder"));
    let asker = trail(folder.path(), 202, &home("asker"));
    let phone = device(PHONE);
    let heartbeat = holder.acquire_heartbeat(&phone).unwrap();
    let short_session = asker.acquire(&phone).unwrap();
    let local = Arc::downgrade(&holder);
    let (sent, mut received) = tokio::sync::mpsc::unbounded_channel();
    holder.watch_heartbeat_release_requests(Arc::new(move |device_id, requested| {
        // The watcher has read the request, but discovery has not acted on it yet.
        short_session.release();
        let after_withdrawal = requested();
        let session = local.upgrade().unwrap().acquire(&device_id).unwrap();
        sent.send(([after_withdrawal, requested()], session)).unwrap();
    }));
    let (surrender, session) = tokio::time::timeout(Duration::from_secs(5), received.recv()).await.unwrap().unwrap();
    assert_eq!(surrender, [false, false]);
    assert_eq!(refusal(&asker, &phone).code, TrailErrorCode::DeviceInUse);
    holder.stop_watching();
    session.release();
    heartbeat.release();
}

#[tokio::test]
async fn ending_a_session_before_the_heartbeat_moves_leaves_no_reservation() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/106
    let folder = tempfile::tempdir().unwrap();
    let (first, second) =
        (trail(folder.path(), 101, home("first").as_str()), trail(folder.path(), 202, home("second").as_str()));
    let phone = device(PHONE);
    let heartbeat = first.acquire_heartbeat(&phone).unwrap();
    let session = second.acquire(&phone).unwrap();
    assert_eq!(refusal(&first, &phone).code, TrailErrorCode::DeviceInUse);
    session.release();
    assert_eq!(first.foreign_holder(&phone), None);
    first.acquire(&phone).unwrap().release();
    heartbeat.release();
}
