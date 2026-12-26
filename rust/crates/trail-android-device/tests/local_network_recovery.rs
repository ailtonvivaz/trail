//! The restart of an adb server that lost Local Network access, over a fake adb and fake processes.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use time::OffsetDateTime;
use trail_android::command::{
    AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination, SharedCommandRunner,
};
use trail_android_device::{
    AndroidADBServerRecord, AndroidADBServerRecordStore, AndroidADBServerSteward, AndroidLocalNetworkEvidence,
    AndroidLocalNetworkEvidenceSource, AndroidLocalNetworkRecovery, AndroidProcessIdentity, AndroidProcessInspecting,
    AndroidProcessStartTime,
};
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_device::LocalNetworkIntent;

struct FakeProcesses {
    me: AndroidProcessIdentity,
    listening: Mutex<Option<i32>>,
}

impl FakeProcesses {
    fn new() -> Arc<Self> {
        let me = AndroidProcessIdentity { pid: 10, started_at: AndroidProcessStartTime::from_unix_seconds(1_000.0) };
        Arc::new(Self { me, listening: Mutex::new(Some(500)) })
    }
}

#[async_trait]
impl AndroidProcessInspecting for FakeProcesses {
    fn current(&self) -> AndroidProcessIdentity {
        self.me
    }

    async fn listening_adb_server_pid(&self) -> Option<i32> {
        *self.listening.lock().unwrap()
    }

    fn is_running(&self, process: &AndroidProcessIdentity) -> bool {
        *process == self.me
    }

    fn start_time(&self, _pid: i32) -> Option<AndroidProcessStartTime> {
        Some(AndroidProcessStartTime::DISTANT_FUTURE)
    }
}

struct FakeAdb {
    calls: Mutex<Vec<Vec<String>>>,
    processes: Arc<FakeProcesses>,
}

impl FakeAdb {
    fn calls(&self) -> Vec<Vec<String>> {
        self.calls.lock().unwrap().clone()
    }
}

impl CommandRunner for FakeAdb {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        self.calls.lock().unwrap().push(command.arguments.clone());
        if command.arguments == ["kill-server"] {
            *self.processes.listening.lock().unwrap() = None;
        } else if command.arguments == ["start-server"] {
            *self.processes.listening.lock().unwrap() = Some(501);
        }
        Ok(CommandResult {
            termination: CommandTermination::Exited(0),
            standard_output: String::new(),
            standard_error: String::new(),
        })
    }
}

struct FakeEvidence {
    current: Mutex<AndroidLocalNetworkEvidence>,
    resets: AtomicUsize,
    sender: EventSender<()>,
    stream: Mutex<Option<EventStream<()>>>,
}

impl FakeEvidence {
    fn new(evidence: AndroidLocalNetworkEvidence) -> Arc<Self> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        Arc::new(Self {
            current: Mutex::new(evidence),
            resets: AtomicUsize::new(0),
            sender,
            stream: Mutex::new(Some(stream)),
        })
    }

    fn set(&self, evidence: AndroidLocalNetworkEvidence) {
        *self.current.lock().unwrap() = evidence;
    }

    fn resets(&self) -> usize {
        self.resets.load(Ordering::SeqCst)
    }
}

impl AndroidLocalNetworkEvidenceSource for FakeEvidence {
    fn local_network_evidence(&self) -> AndroidLocalNetworkEvidence {
        *self.current.lock().unwrap()
    }

    fn changes(&self) -> EventStream<()> {
        self.stream.lock().unwrap().take().expect("one observer")
    }

    fn reset_local_network_evidence(&self) {
        self.resets.fetch_add(1, Ordering::SeqCst);
        self.set(AndroidLocalNetworkEvidence::None);
    }
}

fn denied() -> AndroidLocalNetworkEvidence {
    AndroidLocalNetworkEvidence::Denied(OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap())
}

fn gone_trail() -> AndroidADBServerRecord {
    AndroidADBServerRecord {
        server_pid: 500,
        starter: AndroidProcessIdentity { pid: 99, started_at: AndroidProcessStartTime::from_unix_seconds(500.0) },
    }
}

struct Rig {
    recovery: AndroidLocalNetworkRecovery,
    adb: Arc<FakeAdb>,
    source: Arc<FakeEvidence>,
    /// Holds the record file.
    _folder: tempfile::TempDir,
}

fn rig(evidence: AndroidLocalNetworkEvidence, record: Option<AndroidADBServerRecord>) -> Rig {
    let processes = FakeProcesses::new();
    let folder = tempfile::tempdir().unwrap();
    let store = AndroidADBServerRecordStore::new(folder.path().join("adb-server.json"));
    if let Some(record) = record {
        store.write(&record).unwrap();
    }
    let adb = Arc::new(FakeAdb { calls: Mutex::default(), processes: processes.clone() });
    let source = FakeEvidence::new(evidence);
    let steward = AndroidADBServerSteward::new(
        Some("/sdk/adb".into()),
        adb.clone() as SharedCommandRunner,
        store,
        processes,
        Arc::new(|| Box::pin(async { false })),
    );
    // The user's Wi-Fi gesture already happened: only the evidence drives the recovery.
    let intent = Arc::new(LocalNetworkIntent::new(true));
    let recovery = AndroidLocalNetworkRecovery::new(Arc::new(steward), source.clone(), intent);
    Rig { recovery, adb, source, _folder: folder }
}

fn restarted() -> [[&'static str; 1]; 2] {
    [["kill-server"], ["start-server"]]
}

#[tokio::test]
async fn a_denial_with_a_server_left_by_a_quit_trail_restarts_it_once_and_clears_the_evidence() {
    let rig = rig(denied(), Some(gone_trail()));
    rig.recovery.evaluate().await;
    assert_eq!(rig.adb.calls(), restarted());
    assert_eq!(rig.source.resets(), 1);
    // The new server is this daemon's: a denial again does not restart it.
    rig.source.set(denied());
    rig.recovery.evaluate().await;
    assert_eq!(rig.adb.calls().len(), 2);
    assert_eq!(rig.source.resets(), 1);
}

#[tokio::test]
async fn a_server_another_program_started_is_never_restarted_by_itself() {
    let rig = rig(denied(), None);
    rig.recovery.evaluate().await;
    assert!(rig.adb.calls().is_empty());
    assert_eq!(rig.source.resets(), 0);
}

#[tokio::test]
async fn without_a_denial_nothing_restarts_whatever_left_the_server() {
    for evidence in [AndroidLocalNetworkEvidence::None, AndroidLocalNetworkEvidence::Reachable] {
        let rig = rig(evidence, Some(gone_trail()));
        rig.recovery.evaluate().await;
        assert!(rig.adb.calls().is_empty());
    }
}

#[tokio::test]
async fn the_restart_the_person_agreed_to_restarts_any_server_and_clears_the_evidence() {
    let rig = rig(denied(), None);
    rig.recovery.restart_now().await.unwrap();
    assert_eq!(rig.adb.calls(), restarted());
    assert_eq!(rig.source.resets(), 1);
    assert_eq!(rig.source.local_network_evidence(), AndroidLocalNetworkEvidence::None);
}

#[tokio::test]
async fn the_restart_is_offered_only_for_a_denial_and_a_server_that_is_not_this_trails() {
    assert!(rig(denied(), None).recovery.is_restart_offered().await);
    assert!(rig(denied(), Some(gone_trail())).recovery.is_restart_offered().await);
    let mine = AndroidADBServerRecord { server_pid: 500, starter: FakeProcesses::new().me };
    assert!(!rig(denied(), Some(mine)).recovery.is_restart_offered().await);
    assert!(!rig(AndroidLocalNetworkEvidence::None, None).recovery.is_restart_offered().await);
}

#[tokio::test]
async fn the_started_loop_reacts_to_an_evidence_change() {
    let rig = rig(AndroidLocalNetworkEvidence::None, Some(gone_trail()));
    rig.recovery.start();
    rig.recovery.start();
    rig.source.set(denied());
    rig.source.sender.send(());
    tokio::time::timeout(Duration::from_secs(5), async {
        while rig.source.resets() == 0 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("the loop never restarted the server");
    assert_eq!(rig.source.resets(), 1);
    assert_eq!(rig.adb.calls(), restarted());
    rig.recovery.stop();
}
