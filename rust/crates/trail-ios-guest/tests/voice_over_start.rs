//! The wait for a simulator's VoiceOver to come up, on a virtual clock and a fake VoiceOver that
//! follows a scripted timeline (times measured on iOS 27.2).
#![cfg(target_os = "macos")]

use std::sync::Mutex;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_ios_guest::{IosSimulatorVoiceOverStart, IosSimulatorVoiceOverStartActions, IosSimulatorVoiceOverStatus};

const fn seconds(value: u64) -> Duration {
    Duration::from_secs(value)
}

const fn millis(value: u64) -> Duration {
    Duration::from_millis(value)
}

/// A read while the server is not up blocks this long (measured ~1.6 s).
const SLOW_READ: Duration = millis(1_600);
const FAST_READ: Duration = millis(20);
const HELPER_SPAWN: Duration = millis(2_500);

type Timeline = fn(Duration) -> bool;

#[derive(Default)]
struct Clock {
    elapsed: Duration,
    enables: usize,
    helper_restarts: usize,
    /// When the current helper started; a server that went away leaves it stale.
    helper_started_at: Duration,
    /// Status reads that report the helper stale, from the first.
    stale_reads: usize,
}

struct FakeVoiceOver {
    clock: Mutex<Clock>,
    enabled: Timeline,
    server: Timeline,
    /// The VoiceOver that answered first goes away at this instant; a helper started before it
    /// stays tied to it and never reaches the next one.
    first_server_gone_at: Option<Duration>,
}

impl Default for FakeVoiceOver {
    fn default() -> Self {
        Self { clock: Mutex::default(), enabled: |_| true, server: |_| true, first_server_gone_at: None }
    }
}

impl FakeVoiceOver {
    fn count<T>(&self, read: impl FnOnce(&Clock) -> T) -> T {
        read(&self.clock.lock().unwrap())
    }
}

#[async_trait]
impl IosSimulatorVoiceOverStartActions for FakeVoiceOver {
    async fn enable(&self) -> TrailResult<()> {
        self.clock.lock().unwrap().enables += 1;
        Ok(())
    }

    async fn restart_helper(&self) {
        let mut clock = self.clock.lock().unwrap();
        clock.helper_restarts += 1;
        clock.elapsed += HELPER_SPAWN;
        clock.helper_started_at = clock.elapsed;
    }

    async fn status(&self) -> TrailResult<IosSimulatorVoiceOverStatus> {
        let mut clock = self.clock.lock().unwrap();
        let enabled = (self.enabled)(clock.elapsed);
        let mut answers = enabled && (self.server)(clock.elapsed);
        if let Some(gone) = self.first_server_gone_at
            && clock.elapsed >= gone
            && clock.helper_started_at < gone
        {
            answers = false;
        }
        clock.elapsed += if answers { FAST_READ } else { SLOW_READ };
        let stale = clock.stale_reads > 0;
        clock.stale_reads = clock.stale_reads.saturating_sub(1);
        Ok(IosSimulatorVoiceOverStatus { enabled, server: answers && !stale, stale })
    }

    async fn sleep(&self, duration: Duration) {
        self.clock.lock().unwrap().elapsed += duration;
    }

    fn now(&self) -> Duration {
        self.clock.lock().unwrap().elapsed
    }
}

#[tokio::test]
async fn a_voice_over_that_answers_late_is_started_with_a_single_toggle() {
    let device = FakeVoiceOver { server: |at| at >= seconds(8), ..Default::default() };
    let outcome = IosSimulatorVoiceOverStart::default().run(&device).await.unwrap();
    assert!(outcome.started);
    assert_eq!(device.count(|clock| clock.enables), 1);
    assert_eq!(outcome.reenabled, 0);
}

#[tokio::test]
async fn a_voice_over_that_turns_itself_off_is_turned_on_again() {
    // Off for a while right after the toggle (the previous one going down took it along).
    let device = FakeVoiceOver {
        enabled: |at| at < seconds(5) || at >= seconds(9),
        server: |at| at >= seconds(12),
        ..Default::default()
    };
    let outcome = IosSimulatorVoiceOverStart::default().run(&device).await.unwrap();
    assert!(outcome.started);
    let enables = device.count(|clock| clock.enables);
    assert!(enables >= 2);
    assert_eq!(outcome.reenabled, enables - 1);
}

#[tokio::test]
async fn a_server_that_answers_and_goes_away_gets_a_fresh_helper() {
    // The previous VoiceOver answers for a moment and goes away at 3 s; the new one is up from 7 s,
    // out of reach of a helper that talked to the previous one.
    let device = FakeVoiceOver {
        server: |at| at < seconds(3) || at >= seconds(7),
        first_server_gone_at: Some(seconds(3)),
        ..Default::default()
    };
    let outcome = IosSimulatorVoiceOverStart::default().run(&device).await.unwrap();
    assert!(outcome.started);
    assert_eq!(device.count(|clock| clock.enables), 1);
    assert!(device.count(|clock| clock.helper_restarts) >= 2);
}

#[tokio::test]
async fn a_helper_that_says_it_is_stale_is_replaced() {
    let device = FakeVoiceOver::default();
    device.clock.lock().unwrap().stale_reads = 1;
    let outcome = IosSimulatorVoiceOverStart::default().run(&device).await.unwrap();
    assert!(outcome.started);
    // One restart right after the toggle, one for the stale read.
    assert_eq!(device.count(|clock| clock.helper_restarts), 2);
    assert_eq!(device.count(|clock| clock.enables), 1);
}

#[tokio::test]
async fn one_read_still_off_right_after_the_toggle_is_not_turned_on_again() {
    // The first read after the toggle lags it.
    let device = FakeVoiceOver { enabled: |at| at >= millis(2_600), ..Default::default() };
    let outcome = IosSimulatorVoiceOverStart::default().run(&device).await.unwrap();
    assert!(outcome.started);
    assert_eq!(device.count(|clock| clock.enables), 1);
    assert_eq!(outcome.reenabled, 0);
}

#[tokio::test]
async fn a_server_that_drops_within_the_hold_is_not_a_start() {
    let device = FakeVoiceOver { server: |at| at < seconds(3), ..Default::default() };
    let start = IosSimulatorVoiceOverStart { deadline: seconds(10), ..Default::default() };
    let outcome = start.run(&device).await.unwrap();
    assert!(!outcome.started);
    assert_eq!(device.count(|clock| clock.enables), 1);
}

#[tokio::test]
async fn a_voice_over_that_never_answers_gives_up_at_the_deadline() {
    let device = FakeVoiceOver { server: |_| false, ..Default::default() };
    let outcome = IosSimulatorVoiceOverStart::default().run(&device).await.unwrap();
    assert!(!outcome.started);
    assert!(device.now() < seconds(30) + SLOW_READ + HELPER_SPAWN);
    assert_eq!(outcome.last, Some(IosSimulatorVoiceOverStatus { enabled: true, server: false, stale: false }));
}
