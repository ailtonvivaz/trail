#![cfg(target_os = "macos")]

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_microphone::{
    MICROPHONE_VERIFICATION_DELAYS, MicrophoneActivityInput, MicrophoneListenerCancel, MicrophoneSignal,
    MicrophoneSignalHandler, MicrophoneSignalSource, MicrophoneVerification, SimulatorMicrophoneActivity,
};

use MicrophoneSignal::{DefaultInput, InputDevices, Processes, Running, RunningInput};

struct Audio {
    apps: HashMap<u32, String>,
    running: HashSet<u32>,
    system_input: Option<u32>,
    devices: Vec<u32>,
    rejected: Option<MicrophoneSignal>,
    listeners: HashMap<MicrophoneSignal, MicrophoneSignalHandler>,
    changes: Vec<bool>,
    pending: Vec<MicrophoneVerification>,
    delays: Vec<Duration>,
}

/// The test drives each signal synchronously before changing the next value.
#[derive(Clone)]
struct Signals(Arc<Mutex<Audio>>);

fn apps(entries: &[(u32, &str)]) -> HashMap<u32, String> {
    entries.iter().map(|(process, app)| (*process, (*app).to_owned())).collect()
}

impl Signals {
    fn new() -> Self {
        Self(Arc::new(Mutex::new(Audio {
            apps: apps(&[(21, "com.example.app")]),
            running: HashSet::new(),
            system_input: Some(11),
            devices: vec![11],
            rejected: None,
            listeners: HashMap::new(),
            changes: Vec::new(),
            pending: Vec::new(),
            delays: Vec::new(),
        })))
    }

    fn audio(&self) -> MutexGuard<'_, Audio> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn observe(&self) -> TrailResult<SimulatorMicrophoneActivity> {
        self.observe_input(MicrophoneActivityInput::SystemDefault)
    }

    fn observe_input(&self, input: MicrophoneActivityInput) -> TrailResult<SimulatorMicrophoneActivity> {
        let audio = self.clone();
        SimulatorMicrophoneActivity::with_source(
            "simulator",
            "com.example.app",
            input,
            Arc::new(self.clone()),
            Arc::new(move |running| audio.audio().changes.push(running)),
        )
    }

    fn changes(&self) -> Vec<bool> {
        self.audio().changes.clone()
    }

    fn listening(&self) -> HashSet<MicrophoneSignal> {
        self.audio().listeners.keys().copied().collect()
    }

    fn run(&self, running: &[u32]) {
        self.audio().running = running.iter().copied().collect();
    }

    fn notify(&self, signal: MicrophoneSignal) {
        let listener = self.audio().listeners.get(&signal).cloned();
        if let Some(listener) = listener {
            listener();
        }
    }

    fn pending_count(&self) -> usize {
        self.audio().pending.iter().filter(|work| !work.cancelled.load(std::sync::atomic::Ordering::SeqCst)).count()
    }

    fn verify(&self) {
        let pending = std::mem::take(&mut self.audio().pending);
        pending.into_iter().for_each(MicrophoneVerification::perform);
    }

    /// Runs verifications until none is pending and returns how many ran.
    fn drain(&self) -> usize {
        let mut count = 0;
        while self.pending_count() > 0 {
            self.verify();
            count += 1;
        }
        count
    }

    fn verify_next(&self) {
        let next = self.audio().pending.remove(0);
        next.perform();
    }
}

impl MicrophoneSignalSource for Signals {
    fn applications(&self, native_identifier: &str) -> Result<HashMap<u32, String>, i32> {
        Ok(if native_identifier == "simulator" { self.audio().apps.clone() } else { HashMap::new() })
    }

    fn default_input(&self) -> Result<Option<u32>, i32> {
        Ok(self.audio().system_input)
    }

    fn is_running_input(&self, process: u32) -> Result<bool, i32> {
        Ok(self.audio().running.contains(&process))
    }

    fn input_devices(&self, _process: u32) -> Result<Vec<u32>, i32> {
        Ok(self.audio().devices.clone())
    }

    fn serialize(&self, body: &mut dyn FnMut()) {
        body();
    }

    fn schedule_verification(&self, verification: MicrophoneVerification, delay: Duration) {
        let mut audio = self.audio();
        audio.delays.push(delay);
        audio.pending.push(verification);
    }

    fn listen(
        &self,
        signal: MicrophoneSignal,
        changed: MicrophoneSignalHandler,
    ) -> Result<MicrophoneListenerCancel, i32> {
        if self.audio().rejected == Some(signal) {
            return Err(1);
        }
        self.audio().listeners.insert(signal, changed);
        let audio = self.clone();
        Ok(Box::new(move || drop(audio.audio().listeners.remove(&signal))))
    }
}

#[test]
fn only_the_selected_simulators_installed_app_executable_establishes_identity() {
    let cases = [
        (Some("/CoreSimulator/Devices/sim/data/Containers/Bundle/Application/id/Example.app/Example"), true),
        (Some("/CoreSimulator/Devices/sim2/data/Containers/Bundle/Application/id/Example.app/Example"), false),
        (Some("/CoreSimulator/Devices/other/data/Containers/Bundle/Application/sim/Example.app/Example"), false),
        (Some("/CoreSimulator/Devices/sim/data/Containers/Bundle/Application/id/Example.app/PlugIns/Helper"), false),
        (None, false),
    ];
    for (path, expected) in cases {
        assert_eq!(SimulatorMicrophoneActivity::owns_executable(path, "sim"), expected, "{path:?}");
    }
}

#[test]
fn an_app_can_launch_exit_while_recording_and_relaunch_under_a_new_process() {
    let audio = Signals::new();
    audio.audio().apps = apps(&[(21, "com.example.other")]);
    audio.run(&[21, 22, 23]);
    let _activity = audio.observe().unwrap();

    audio.audio().apps.insert(22, "com.example.app".to_owned());
    audio.notify(Processes);
    audio.audio().apps.remove(&22);
    audio.notify(Processes);
    audio.audio().apps.insert(23, "com.example.app".to_owned());
    audio.notify(Processes);

    assert_eq!(audio.changes(), [false, true, false, true]);
    assert_eq!(
        audio.listening(),
        HashSet::from([Processes, DefaultInput, Running(23), RunningInput(23), InputDevices(23)])
    );
}

#[test]
fn a_fixed_device_counts_only_when_the_app_reads_that_device() {
    let audio = Signals::new();
    audio.run(&[21]);
    audio.audio().devices = vec![11];
    let _activity = audio.observe_input(MicrophoneActivityInput::Device(42)).unwrap();
    audio.audio().devices = vec![42];
    audio.notify(InputDevices(21));

    assert_eq!(audio.changes(), [false, true]);
}

#[test]
fn one_notification_for_an_exit_and_relaunch_still_separates_the_recordings() {
    let audio = Signals::new();
    audio.run(&[21]);
    let _activity = audio.observe().unwrap();
    audio.audio().apps = apps(&[(22, "com.example.app")]);
    audio.run(&[22]);
    audio.notify(Processes);

    assert_eq!(audio.changes(), [true, false, true]);
}

#[test]
fn an_input_that_starts_late_is_read_again_a_bounded_number_of_times_per_burst() {
    let audio = Signals::new();
    let _activity = audio.observe().unwrap();
    // The reads after the initial snapshot end on their own.
    assert_eq!(audio.drain(), MICROPHONE_VERIFICATION_DELAYS.len());
    audio.audio().delays.clear();

    audio.notify(Running(21));
    audio.notify(InputDevices(21));
    audio.notify(Running(21));
    assert_eq!(audio.pending_count(), 1);
    audio.run(&[21]);
    audio.verify();
    audio.run(&[]);
    audio.notify(Running(21));
    let reads = audio.drain();

    assert_eq!(audio.changes(), [false, true, false]);
    assert_eq!(reads, MICROPHONE_VERIFICATION_DELAYS.len());
    // The last burst used every read, each later than the one before.
    let delays = audio.audio().delays.clone();
    assert_eq!(delays[delays.len() - 4..], MICROPHONE_VERIFICATION_DELAYS);
}

#[test]
fn an_input_bit_that_settles_after_the_first_verification_is_still_seen() {
    let audio = Signals::new();
    let _activity = audio.observe().unwrap();
    audio.notify(Running(21));
    audio.notify(InputDevices(21));
    audio.verify();
    assert_eq!(audio.changes(), [false]);
    audio.run(&[21]);
    audio.verify();

    assert_eq!(audio.changes(), [false, true]);
    assert_eq!(audio.pending_count(), 0);
}

#[test]
fn a_newly_discovered_process_can_start_input_without_another_notification() {
    let audio = Signals::new();
    audio.audio().apps.clear();
    let _activity = audio.observe().unwrap();
    audio.audio().apps.insert(21, "com.example.app".to_owned());
    audio.notify(Processes);
    audio.run(&[21]);
    audio.verify();

    assert_eq!(audio.changes(), [false, true]);
    assert_eq!(audio.pending_count(), 0);
}

#[test]
fn an_old_verification_cannot_publish_the_replacement_process_before_its_own() {
    let audio = Signals::new();
    let _activity = audio.observe().unwrap();
    audio.audio().apps = apps(&[(22, "com.example.app")]);
    audio.notify(Processes);
    audio.run(&[22]);
    audio.verify_next();
    assert_eq!(audio.changes(), [false]);
    audio.verify();
    assert_eq!(audio.changes(), [false, true]);
}

#[test]
fn starting_stopping_and_starting_again_emits_only_transitions() {
    let audio = Signals::new();
    let _activity = audio.observe().unwrap();
    audio.run(&[21]);
    audio.notify(RunningInput(21));
    audio.notify(Processes);
    audio.notify(InputDevices(21));
    audio.run(&[]);
    audio.notify(RunningInput(21));
    audio.run(&[21]);
    audio.notify(RunningInput(21));

    assert_eq!(audio.changes(), [false, true, false, true]);
}

#[test]
fn a_running_app_must_follow_the_current_default_input() {
    let audio = Signals::new();
    audio.run(&[21]);
    let _activity = audio.observe().unwrap();
    audio.audio().system_input = Some(12);
    audio.notify(DefaultInput);
    audio.audio().devices = vec![12];
    audio.notify(InputDevices(21));
    audio.audio().system_input = None;
    audio.notify(DefaultInput);

    assert_eq!(audio.changes(), [true, false, true, false]);
}

#[test]
fn an_unknown_absent_or_ambiguous_input_cannot_establish_activity() {
    for devices in [vec![], vec![0], vec![12], vec![11, 12]] {
        let audio = Signals::new();
        audio.run(&[21]);
        audio.audio().devices = devices.clone();
        if devices == [0] {
            audio.audio().system_input = Some(0);
        }
        let _activity = audio.observe().unwrap();

        assert_eq!(audio.changes(), [false], "{devices:?}");
    }
}

#[test]
fn closing_twice_removes_all_listeners_and_drops_already_queued_signals() {
    let audio = Signals::new();
    let activity = audio.observe().unwrap();
    let queued = audio.audio().listeners.get(&RunningInput(21)).cloned().unwrap();
    activity.close();
    activity.close();
    audio.run(&[21]);
    queued();
    audio.verify();

    assert_eq!(audio.changes(), [false]);
    assert_eq!(audio.listening(), HashSet::new());
}

#[test]
fn a_failed_subscription_leaves_no_listeners_or_snapshot() {
    let audio = Signals::new();
    audio.audio().rejected = Some(InputDevices(21));

    let error = audio.observe().err().unwrap();

    assert_eq!(
        error,
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "Could not prepare the simulator microphone.")
    );
    assert_eq!(audio.changes(), Vec::<bool>::new());
    assert_eq!(audio.listening(), HashSet::new());
}

#[test]
fn a_process_lost_while_subscribing_leaves_the_observer_ready_for_the_next_launch() {
    let audio = Signals::new();
    audio.audio().apps.clear();
    let _activity = audio.observe().unwrap();
    audio.audio().apps.insert(21, "com.example.app".to_owned());
    audio.audio().rejected = Some(InputDevices(21));
    audio.notify(Processes);
    assert_eq!(audio.listening(), HashSet::from([Processes, DefaultInput]));

    audio.audio().apps = apps(&[(22, "com.example.app")]);
    audio.run(&[22]);
    audio.notify(Processes);
    assert_eq!(audio.changes(), [false, true]);
}
