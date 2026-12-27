//! One `os_trace_relay` stream of the whole device per generation, shared by whoever follows a process.
//!
//! The iPhone's log service (`diagnosticd`) notices that the reader of a stream left only when it writes to it. The
//! stream of one process stops writing when that process is idle or gone, so once closed it stays held on the device;
//! near 256 of those the service takes a whole core and every process that logs waits for it, until the iPhone stops
//! answering (iOS 27.3). The stream of the whole device always has a line to write, so it is let go when it closes.
//! For the same reason the device is never asked to filter by process: the filter is here.
//!
//! The stream opens with its first follower and closes [`LINGER`] after the last one leaves, so an app opened again
//! does not open it again. Debug lines are not in it: with them every process of the device sends its own.

use std::future::Future;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex as StdMutex, MutexGuard, PoisonError};
use std::time::Duration;

use idevice::IdeviceError;
use idevice::services::os_trace_relay::{OsTraceLog, OsTraceRelayReceiver};
use tokio::sync::{Mutex, mpsc, watch};
use tokio::task::JoinHandle;

use crate::generation::Failure;
use crate::logs::{Counters, LogRecord, MAX_CONSECUTIVE_MALFORMED, QUEUE_CAPACITY, enqueue};
use crate::tools::failure;

/// How long the shared stream stays open without a follower.
pub(crate) const LINGER: Duration = Duration::from_secs(5);

/// The lines a stream gives, one by one (the relay; a script in tests).
pub(crate) trait LogSource: Send + 'static {
    fn next(&mut self) -> impl Future<Output = Result<OsTraceLog, IdeviceError>> + Send;
}

impl LogSource for OsTraceRelayReceiver {
    fn next(&mut self) -> impl Future<Output = Result<OsTraceLog, IdeviceError>> + Send {
        OsTraceRelayReceiver::next(self)
    }
}

/// Which processes a follower wants: every one, or these pids.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Processes {
    All,
    Only(Vec<u32>),
}

impl Processes {
    fn include(&self, pid: u32) -> bool {
        match self {
            Self::All => true,
            Self::Only(pids) => pids.contains(&pid),
        }
    }
}

struct Follower {
    id: u64,
    processes: Processes,
    queue: mpsc::Sender<LogRecord>,
    counters: Arc<Counters>,
    ended: Arc<StdMutex<Option<Failure>>>,
}

struct State {
    next_id: u64,
    followers: Vec<Follower>,
    /// Whether a reader takes new followers. It stops in the same step as it finds none.
    reading: bool,
    reader: Option<JoinHandle<()>>,
}

#[derive(Clone)]
pub(crate) struct SharedLogs {
    state: Arc<StdMutex<State>>,
    /// Followers now, for the reader to know when it is alone.
    count: watch::Sender<usize>,
    /// One opening at a time: two followers that arrive together share the stream.
    opening: Arc<Mutex<()>>,
    linger: Duration,
}

/// The lines of one follower. Dropping it stops following.
pub(crate) struct Followed {
    id: u64,
    logs: SharedLogs,
    pub(crate) entries: mpsc::Receiver<LogRecord>,
    pub(crate) counters: Arc<Counters>,
    ended: Arc<StdMutex<Option<Failure>>>,
}

fn lock<T>(cell: &StdMutex<T>) -> MutexGuard<'_, T> {
    cell.lock().unwrap_or_else(PoisonError::into_inner)
}

impl SharedLogs {
    /// `linger`: how long the stream stays open without a follower.
    pub(crate) fn new(linger: Duration) -> Self {
        Self {
            state: Arc::new(StdMutex::new(State { next_id: 0, followers: Vec::new(), reading: false, reader: None })),
            count: watch::Sender::new(0),
            opening: Arc::default(),
            linger,
        }
    }

    /// Closes the stream now, whoever follows it.
    pub(crate) async fn close(&self) {
        let reader = lock(&self.state).reader.take();
        if let Some(reader) = reader {
            reader.abort();
            // Aborted, or ended before: either way it is gone.
            let _ = reader.await;
        }
    }

    /// Follows `processes` on the open stream; `open` starts one when there is none.
    pub(crate) async fn follow<S: LogSource>(
        &self,
        processes: Processes,
        open: impl Future<Output = Result<S, Failure>>,
    ) -> Result<Followed, Failure> {
        let _opening = self.opening.lock().await;
        if let Some(followed) = self.join(&processes) {
            return Ok(followed);
        }
        let source = open.await?;
        lock(&self.state).reading = true;
        let followed = self.join(&processes).expect("the stream was just marked as open");
        let reader = tokio::spawn(self.clone().read(source));
        lock(&self.state).reader = Some(reader);
        Ok(followed)
    }

    fn join(&self, processes: &Processes) -> Option<Followed> {
        let mut state = lock(&self.state);
        if !state.reading {
            return None;
        }
        state.next_id += 1;
        let id = state.next_id;
        let (queue, entries) = mpsc::channel(QUEUE_CAPACITY);
        let (counters, ended) = (Arc::new(Counters::default()), Arc::default());
        state.followers.push(Follower {
            id,
            processes: processes.clone(),
            queue,
            counters: Arc::clone(&counters),
            ended: Arc::clone(&ended),
        });
        self.count.send_replace(state.followers.len());
        Some(Followed { id, logs: self.clone(), entries, counters, ended })
    }

    fn leave(&self, id: u64) {
        let mut state = lock(&self.state);
        state.followers.retain(|follower| follower.id != id);
        self.count.send_replace(state.followers.len());
    }

    /// Reads until the stream fails, telling every follower why, or until nobody follows.
    async fn read(self, source: impl LogSource) {
        tokio::select! {
            failure = self.deliver(source) => {
                let mut state = lock(&self.state);
                state.reading = false;
                for follower in state.followers.drain(..) {
                    // Before its queue closes, which is what it waits for.
                    *lock(&follower.ended) = Some(failure.clone());
                }
                self.count.send_replace(0);
            }
            () = self.alone() => {}
        }
    }

    /// Hands each line to those who want it; why the stream ended. A packet that does not decode is counted and
    /// skipped (it was read whole, the stream stays aligned) up to a limit in a row.
    async fn deliver(&self, mut source: impl LogSource) -> Failure {
        let mut consecutive = 0u32;
        loop {
            match source.next().await {
                Ok(log) => {
                    consecutive = 0;
                    self.hand(log);
                }
                Err(IdeviceError::UnexpectedResponse(_)) if consecutive < MAX_CONSECUTIVE_MALFORMED => {
                    consecutive += 1;
                    for follower in &lock(&self.state).followers {
                        follower.counters.malformed.fetch_add(1, Ordering::AcqRel);
                    }
                }
                Err(error) => return failure(&error),
            }
        }
    }

    fn hand(&self, log: OsTraceLog) {
        let state = lock(&self.state);
        let pid = log.pid;
        let mut wanting = state.followers.iter().filter(|follower| follower.processes.include(pid)).peekable();
        if wanting.peek().is_none() {
            return;
        }
        let record = LogRecord::from(log);
        for follower in wanting {
            // A closed queue is a follower about to leave.
            enqueue(&follower.queue, record.clone(), &follower.counters);
        }
    }

    /// Returns once nobody followed for `linger`, with the stream closed to new followers.
    async fn alone(&self) {
        let mut count = self.count.subscribe();
        loop {
            // `self` holds the sender: neither wait can fail.
            let _ = count.wait_for(|count| *count == 0).await;
            if tokio::time::timeout(self.linger, count.wait_for(|count| *count > 0)).await.is_ok() {
                continue;
            }
            let mut state = lock(&self.state);
            if state.followers.is_empty() {
                state.reading = false;
                return;
            }
        }
    }
}

impl Followed {
    /// Why the stream ended, once `entries` closed.
    pub(crate) fn failure(&self) -> Option<Failure> {
        lock(&self.ended).clone()
    }
}

impl Drop for Followed {
    fn drop(&mut self) {
        self.logs.leave(self.id);
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use std::sync::atomic::AtomicUsize;

    use idevice::services::os_trace_relay::LogLevel;
    use tokio::time::Instant;

    use super::*;

    /// A stream the test writes; `open` counts the live ones.
    struct Script {
        lines: mpsc::UnboundedReceiver<Result<OsTraceLog, IdeviceError>>,
        open: Arc<AtomicUsize>,
    }

    impl LogSource for Script {
        async fn next(&mut self) -> Result<OsTraceLog, IdeviceError> {
            match self.lines.recv().await {
                Some(line) => line,
                None => Err(IdeviceError::Socket(std::io::ErrorKind::UnexpectedEof.into())),
            }
        }
    }

    impl Drop for Script {
        fn drop(&mut self) {
            self.open.fetch_sub(1, Ordering::SeqCst);
        }
    }

    pub(crate) fn line(pid: u32, message: &str) -> OsTraceLog {
        OsTraceLog {
            pid,
            timestamp: Default::default(),
            level: LogLevel::Notice,
            image_name: "Example".into(),
            filename: "/usr/libexec/example".into(),
            message: message.into(),
            label: None,
            procid: u64::from(pid),
            thread_id: 1,
            image_offset: 0,
            image_uuid: uuid::Uuid::nil(),
            process_image_uuid: uuid::Uuid::nil(),
            mach_timestamp: 0,
        }
    }

    type Lines = mpsc::UnboundedSender<Result<OsTraceLog, IdeviceError>>;

    #[derive(Default)]
    struct Device {
        open: Arc<AtomicUsize>,
        opened: Arc<StdMutex<Vec<Lines>>>,
    }

    impl Device {
        async fn stream(&self) -> Result<Script, Failure> {
            let (sender, lines) = mpsc::unbounded_channel();
            lock(&self.opened).push(sender);
            self.open.fetch_add(1, Ordering::SeqCst);
            Ok(Script { lines, open: self.open.clone() })
        }

        fn send(&self, log: Result<OsTraceLog, IdeviceError>) {
            lock(&self.opened).last().unwrap().send(log).unwrap();
        }

        /// Streams opened so far, and open now.
        fn streams(&self) -> (usize, usize) {
            (lock(&self.opened).len(), self.open.load(Ordering::SeqCst))
        }
    }

    async fn next(followed: &mut Followed) -> Option<(u32, String)> {
        followed.entries.recv().await.map(|record| (record.pid, record.message))
    }

    #[tokio::test(start_paused = true)]
    async fn followers_share_one_stream_and_each_gets_only_its_processes() {
        let (device, logs) = (Device::default(), SharedLogs::new(LINGER));
        let mut app = logs.follow(Processes::Only(vec![7]), device.stream()).await.unwrap();
        let mut system = logs.follow(Processes::Only(vec![1, 2]), device.stream()).await.unwrap();
        let mut all = logs.follow(Processes::All, device.stream()).await.unwrap();
        for (pid, message) in [(7, "a"), (1, "b"), (9, "c"), (2, "d"), (7, "e")] {
            device.send(Ok(line(pid, message)));
        }
        assert_eq!([next(&mut app).await, next(&mut app).await], [Some((7, "a".into())), Some((7, "e".into()))]);
        assert_eq!([next(&mut system).await, next(&mut system).await], [Some((1, "b".into())), Some((2, "d".into()))]);
        for (pid, message) in [(7, "a"), (1, "b"), (9, "c"), (2, "d"), (7, "e")] {
            assert_eq!(next(&mut all).await, Some((pid, message.into())));
        }
        assert_eq!(device.streams(), (1, 1));
    }

    /// The regression: an app opened hundreds of times opened as many streams, which the device kept.
    #[tokio::test(start_paused = true)]
    async fn an_app_opened_again_and_again_keeps_the_same_stream() {
        let (device, logs) = (Device::default(), SharedLogs::new(LINGER));
        for pid in 0..300 {
            let mut app = logs.follow(Processes::Only(vec![pid]), device.stream()).await.unwrap();
            device.send(Ok(line(pid, "started")));
            assert_eq!(next(&mut app).await, Some((pid, "started".into())));
            drop(app);
            tokio::time::sleep(LINGER / 2).await;
        }
        assert_eq!(device.streams(), (1, 1));
    }

    #[tokio::test(start_paused = true)]
    async fn the_stream_closes_after_the_last_follower_left_and_opens_again_for_the_next() {
        let (device, logs) = (Device::default(), SharedLogs::new(LINGER));
        let first = logs.follow(Processes::All, device.stream()).await.unwrap();
        let second = logs.follow(Processes::All, device.stream()).await.unwrap();
        drop(first);
        tokio::time::sleep(LINGER * 3).await;
        assert_eq!(device.streams(), (1, 1));

        let left = Instant::now();
        drop(second);
        while device.streams().1 > 0 {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        assert!((LINGER..LINGER * 2).contains(&left.elapsed()));

        let mut third = logs.follow(Processes::Only(vec![7]), device.stream()).await.unwrap();
        device.send(Ok(line(7, "again")));
        assert_eq!(next(&mut third).await, Some((7, "again".into())));
        assert_eq!(device.streams(), (2, 1));
    }

    #[tokio::test(start_paused = true)]
    async fn a_stream_that_fails_tells_every_follower_and_the_next_one_opens_another() {
        let (device, logs) = (Device::default(), SharedLogs::new(LINGER));
        let mut first = logs.follow(Processes::Only(vec![7]), device.stream()).await.unwrap();
        let mut second = logs.follow(Processes::All, device.stream()).await.unwrap();
        device.send(Err(IdeviceError::Socket(std::io::ErrorKind::ConnectionReset.into())));
        assert_eq!((next(&mut first).await, next(&mut second).await), (None, None));
        assert_eq!(first.failure().map(|(kind, _)| kind), Some("unavailable"));
        assert_eq!(second.failure(), first.failure());

        let _third = logs.follow(Processes::All, device.stream()).await.unwrap();
        // The ones that ended leave without touching the new stream.
        drop((first, second));
        tokio::time::sleep(LINGER * 2).await;
        assert_eq!(device.streams(), (2, 1));
    }

    #[tokio::test(start_paused = true)]
    async fn a_packet_that_does_not_decode_is_counted_until_too_many_in_a_row() {
        let (device, logs) = (Device::default(), SharedLogs::new(LINGER));
        let mut app = logs.follow(Processes::Only(vec![7]), device.stream()).await.unwrap();
        let malformed = || Err(IdeviceError::UnexpectedResponse("short".into()));
        device.send(malformed());
        device.send(Ok(line(7, "a")));
        assert_eq!(next(&mut app).await, Some((7, "a".into())));
        assert_eq!(app.counters.take(), (0, 1));
        for _ in 0..=MAX_CONSECUTIVE_MALFORMED {
            device.send(malformed());
        }
        assert_eq!(next(&mut app).await, None);
        assert_eq!(app.counters.take(), (0, u64::from(MAX_CONSECUTIVE_MALFORMED)));
        assert!(app.failure().is_some());
    }

    #[tokio::test(start_paused = true)]
    async fn a_stream_that_does_not_open_is_told_and_leaves_nothing_behind() {
        let (device, logs) = (Device::default(), SharedLogs::new(LINGER));
        let refused = async { Err::<Script, _>(("refused", "no".to_string())) };
        assert_eq!(logs.follow(Processes::All, refused).await.err(), Some(("refused", "no".to_string())));
        let _next = logs.follow(Processes::All, device.stream()).await.unwrap();
        assert_eq!(device.streams(), (1, 1));
    }
}
