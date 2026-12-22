//! The sampling turns, the folder watch, the process watch and the merged follow.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;
use tokio::sync::{Semaphore, mpsc};
use tokio::time::timeout;
use trail_base::{
    Buffering, ContinuousRuntimeClock, DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, event_stream,
};
use trail_diagnostics::*;

fn scope() -> PerformanceSamplingScope {
    PerformanceSamplingScope {
        device_id: DeviceId::new(DeviceNamespace::IosSimulator, "PERFORMANCE-COORDINATOR-TEST").unwrap(),
        session_id: "performance-session".into(),
        generation: 7,
        boot_identity: "performance-boot".into(),
        target: PerformanceSamplingTarget::ExplicitProcess(42),
    }
}

struct Probe {
    started: mpsc::UnboundedSender<u32>,
    release: Semaphore,
    count: AtomicUsize,
}

impl Probe {
    fn new() -> (Arc<Self>, mpsc::UnboundedReceiver<u32>) {
        let (started, starts) = mpsc::unbounded_channel();
        (Arc::new(Self { started, release: Semaphore::new(0), count: AtomicUsize::new(0) }), starts)
    }

    fn sample(
        self: &Arc<Self>,
        coordinator: &Arc<PerformanceSamplingCoordinator>,
        result: u32,
    ) -> tokio::task::JoinHandle<u32> {
        let (probe, coordinator) = (self.clone(), coordinator.clone());
        tokio::spawn(async move {
            coordinator
                .sample(scope(), async move {
                    probe.count.fetch_add(1, Ordering::SeqCst);
                    probe.started.send(result).unwrap();
                    probe.release.acquire().await.unwrap().forget();
                    result
                })
                .await
        })
    }
}

#[tokio::test]
async fn the_same_target_owns_one_window_at_a_time() {
    let coordinator = Arc::new(PerformanceSamplingCoordinator::new());
    let (probe, mut starts) = Probe::new();
    let first = probe.sample(&coordinator, 1);
    assert_eq!(starts.recv().await, Some(1));
    let second = probe.sample(&coordinator, 2);
    tokio::task::yield_now().await;
    assert!(starts.try_recv().is_err());
    probe.release.add_permits(1);
    assert_eq!(first.await.unwrap(), 1);
    assert_eq!(starts.recv().await, Some(2));
    probe.release.add_permits(1);
    assert_eq!(second.await.unwrap(), 2);
}

#[tokio::test]
async fn a_cancelled_queued_caller_never_samples_and_does_not_keep_the_turn() {
    let coordinator = Arc::new(PerformanceSamplingCoordinator::new());
    let (probe, mut starts) = Probe::new();
    let active = probe.sample(&coordinator, 1);
    assert_eq!(starts.recv().await, Some(1));
    let cancelled = probe.sample(&coordinator, 2);
    tokio::task::yield_now().await;
    cancelled.abort();
    assert!(cancelled.await.unwrap_err().is_cancelled());
    probe.release.add_permits(1);
    assert_eq!(active.await.unwrap(), 1);
    assert_eq!(probe.count.load(Ordering::SeqCst), 1);
    probe.release.add_permits(1);
    assert_eq!(probe.sample(&coordinator, 3).await.unwrap(), 3);
}

const ROOT: &str = "/private/var/folders/watch";

fn relevant(paths: &[&str], depth: &FileTreeDepth) -> bool {
    let paths: Vec<PathBuf> = paths.iter().map(PathBuf::from).collect();
    FileTreeWatcher::is_relevant(&paths, Path::new(ROOT), depth)
}

#[test]
fn which_file_changes_are_worth_a_signal() {
    let depth = FileTreeDepth::Files { ignoring: vec!["tmp/".into()] };
    let inside = |path: &str| format!("{ROOT}/{path}");
    for (path, expected) in [
        ("prefs.plist", true),
        ("Library/Caches/a.db", true),
        ("tmp/scratch", false),
        ("tmp/a/b", false),
        ("data/tmp/x", true),
        ("tmpfile", true),
    ] {
        assert_eq!(relevant(&[&inside(path)], &depth), expected, "{path}");
    }
    assert!(relevant(&[&inside("tmp/x"), &inside("a")], &depth));
    assert!(relevant(&["/private/var/folders"], &depth));
    assert!(!relevant(&[], &depth));
    assert!(relevant(&[&inside("tmp/scratch")], &FileTreeDepth::Files { ignoring: Vec::new() }));
}

#[test]
fn which_entry_changes_are_worth_a_signal() {
    let item = format!("{ROOT}/one.trailcapture");
    let deep = format!("{item}/frames");
    let depth = FileTreeDepth::Entries;
    assert!(relevant(&[ROOT], &depth));
    assert!(!relevant(&[&item], &depth));
    assert!(!relevant(&[&deep], &depth));
    assert!(relevant(&[&item, ROOT], &depth));
    assert!(relevant(&["/private/var/folders"], &depth));
    assert!(!relevant(&[], &depth));
}

#[cfg(target_os = "macos")]
#[test]
fn the_watched_root_is_the_real_path() {
    assert_eq!(FileTreeWatcher::canonical_path(Path::new("/var/tmp")), Path::new("/private/var/tmp"));
}

#[test]
fn a_folder_that_does_not_exist_keeps_its_normalized_path() {
    assert_eq!(
        FileTreeWatcher::canonical_path(Path::new("/no-such-trail-folder/a/../b")),
        Path::new("/no-such-trail-folder/b")
    );
}

async fn signals(changes: &mut EventStream<()>, change: impl FnOnce()) -> bool {
    // Lets the stream start, and drops what the folder's own creation reported.
    tokio::time::sleep(Duration::from_millis(500)).await;
    while changes.try_next().is_some() {}
    change();
    timeout(Duration::from_secs(5), changes.next()).await.is_ok_and(|signal| signal.is_some())
}

#[tokio::test]
async fn an_entry_added_or_removed_signals() {
    let folder = tempfile::tempdir().unwrap();
    let watcher = FileTreeWatcher::new(ContinuousRuntimeClock::shared());
    let mut changes = watcher.changes(folder.path(), FileTreeDepth::Entries, "test.entries").unwrap();
    let item = folder.path().join("one.trailcapture");
    assert!(signals(&mut changes, || std::fs::create_dir(&item).unwrap()).await);
    assert!(signals(&mut changes, || std::fs::remove_dir(&item).unwrap()).await);
}

#[tokio::test]
async fn a_write_in_the_folder_signals() {
    let folder = tempfile::tempdir().unwrap();
    let watcher = FileTreeWatcher::new(ContinuousRuntimeClock::shared());
    let depth = FileTreeDepth::Files { ignoring: vec!["tmp/".into()] };
    let mut changes = watcher.changes(folder.path(), depth, "test.files").unwrap();
    assert!(signals(&mut changes, || std::fs::write(folder.path().join("prefs.plist"), "value").unwrap()).await);
}

#[tokio::test]
async fn a_folder_that_is_gone_ends_the_stream() {
    let watcher = FileTreeWatcher::new(ContinuousRuntimeClock::shared());
    let mut changes = watcher
        .changes(Path::new("/no-such-trail-folder"), FileTreeDepth::Entries, "test.gone")
        .unwrap();
    assert_eq!(timeout(Duration::from_secs(5), changes.next()).await.unwrap(), None);
}

#[cfg(unix)]
mod processes {
    use super::*;
    use std::process::{Child, Command};

    /// How long a test watches for a signal that must not come.
    const QUIET: Duration = Duration::from_millis(300);

    struct Sleeper(Child);

    impl Sleeper {
        fn new() -> Self {
            Self(Command::new("sleep").arg("30").spawn().unwrap())
        }

        fn pid(&self) -> i32 {
            i32::try_from(self.0.id()).unwrap()
        }

        /// Ends the process and leaves it uncollected.
        fn terminate(&mut self) {
            self.0.kill().unwrap();
        }

        fn reap(&mut self) {
            let _ = self.0.kill();
            self.0.wait().unwrap();
        }
    }

    impl Drop for Sleeper {
        fn drop(&mut self) {
            self.reap();
        }
    }

    fn watcher() -> ProcessExitWatcher {
        ProcessExitWatcher::new("test", ContinuousRuntimeClock::shared())
    }

    async fn signalled(changes: &mut EventStream<()>) -> bool {
        timeout(Duration::from_secs(5), changes.next()).await.is_ok()
    }

    #[tokio::test]
    async fn a_watched_process_exiting_signals() {
        let mut child = Sleeper::new();
        let watcher = watcher();
        let mut changes = watcher.changes();
        watcher.watch(&HashSet::from([child.pid()]));
        assert_eq!(watcher.watched_process_ids(), HashSet::from([child.pid()]));
        assert!(timeout(QUIET, changes.next()).await.is_err());
        child.terminate();
        assert!(signalled(&mut changes).await);
        assert!(watcher.watched_process_ids().is_empty());
    }

    #[tokio::test]
    async fn replacing_the_set_drops_the_old_pid_and_watches_the_new_one() {
        let mut first = Sleeper::new();
        let mut second = Sleeper::new();
        let watcher = watcher();
        let mut changes = watcher.changes();
        watcher.watch(&HashSet::from([first.pid()]));
        watcher.watch(&HashSet::from([second.pid()]));
        assert_eq!(watcher.watched_process_ids(), HashSet::from([second.pid()]));
        first.reap();
        assert!(timeout(QUIET, changes.next()).await.is_err());
        second.terminate();
        assert!(signalled(&mut changes).await);
    }

    #[tokio::test]
    async fn a_pid_already_gone_signals_at_once_and_is_not_kept() {
        let mut child = Sleeper::new();
        child.reap();
        let watcher = watcher();
        let mut changes = watcher.changes();
        watcher.watch(&HashSet::from([child.pid()]));
        assert!(signalled(&mut changes).await);
        assert!(watcher.watched_process_ids().is_empty());
    }
}

fn source() -> (trail_base::EventSender<Result<u32, TrailError>>, LogFollowProviderSubscription, Arc<AtomicUsize>) {
    let (sender, events) = event_stream(Buffering::Unbounded);
    let (entries, stream) = event_stream(Buffering::Unbounded);
    let closed = Arc::new(AtomicUsize::new(0));
    let count = closed.clone();
    let relay = entries.clone();
    tokio::spawn(async move {
        let mut events: EventStream<Result<u32, TrailError>> = events;
        while let Some(event) = events.next().await {
            relay.send(event.map(|number| {
                LogFollowProviderEvent::Entry(LogEntry::new(number.to_string(), LogSeverity::Info, "m"))
            }));
        }
        relay.finish();
    });
    let subscription = LogFollowProviderSubscription::new(stream, move || {
        count.fetch_add(1, Ordering::SeqCst);
        async {}
    });
    (sender, subscription, closed)
}

#[tokio::test]
async fn a_merged_follow_ends_with_its_primary_and_closes_every_source() {
    let (primary_events, primary, primary_closed) = source();
    let (secondary_events, secondary, secondary_closed) = source();
    let mut merged = LogSourceMerge::follow(primary, vec![secondary]);
    let failure = TrailError::new(TrailErrorCode::Internal, "gone");
    secondary_events.send(Err(failure.clone()));
    primary_events.send(Ok(1));
    assert!(matches!(merged.events.next().await, Some(Ok(LogFollowProviderEvent::Entry(entry))) if entry.raw == "1"));
    primary_events.send(Err(failure.clone()));
    assert_eq!(merged.events.next().await, Some(Err(failure)));
    assert_eq!(merged.events.next().await, None);
    merged.close().await;
    assert_eq!((primary_closed.load(Ordering::SeqCst), secondary_closed.load(Ordering::SeqCst)), (1, 1));
}
