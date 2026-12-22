//! The sound of one iOS Simulator, taken with a Core Audio process tap on every audio process that
//! descends from the simulator's `launchd_sim` (the one whose arguments carry the UDID). The tap
//! is private, does not mute the host and mixes down to stereo; an aggregate device with only that
//! tap is what the IOProc reads. The IOProc is not called while the simulator is silent: the sink
//! fills the gap with silence from the host stamps.
//!
//! Following processes: a process that starts playing after the tap exists (VoiceOver's `vot`, the
//! app) is not in it. A listener on the system's process-object list first asks the running tap to
//! take the new list. Core Audio can refuse that for a tap in use (seen: `'!hog'`, every time, so
//! the recording stayed silent); the tap and its aggregate are then rebuilt with the new list, the
//! new chain built before the old one stops so the gap is only the switch itself, which the sink
//! fills with silence. A rebuild that fails is logged at error level and ends the track: a track
//! that cannot follow the device is not passed off as its sound.
//!
//! Lifecycle: `start` returns at once and does the whole setup on the control queue; `stop` runs
//! the teardown on the same queue behind it, so a stop right after a start never leaves a tap
//! behind. Every Core Audio object created is destroyed on the failing path too.
//!
//! Threading: the control queue (serial) owns the state and all Core Audio setup, teardown and
//! listener work. The IOProc runs on the io queue (serial, not the HAL's realtime thread), copies
//! the buffers and hands them to the sink there, so a slow sink can never stall the HAL. Old and
//! new chains share that queue, so blocks reach the sink in order across a rebuild.
//!
//! Permission: `start` asks the system audio gate before any tap exists; refused means the setting
//! is off (the video asked for sound anyway), the sink is abandoned as sound setting off and
//! nothing is created. A tap macOS refuses reports denied to the intent and abandons as permission
//! denied; any other failure abandons as capture failed with the status in the error log. Usually
//! macOS does not refuse: without the permission the tap runs and delivers zeros. So `stop` reads
//! the permission, and a track of zeros without it is abandoned as permission denied too.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use bytes::Bytes;
use objc2_core_audio::{kAudioHardwareUnspecifiedError, kAudioHardwareUnsupportedOperationError};
use objc2_core_audio_types::{
    kAudioFormatFlagIsFloat, kAudioFormatFlagIsNonInterleaved, kAudioFormatFlagIsSignedInteger, kAudioFormatLinearPCM,
};
use tokio::sync::oneshot;
use trail_device::{SystemAudioPermission, SystemAudioRecordingEnvironment};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::ScreenVideoSoundUnavailableReason;

use super::host_processes::HostProcesses;
use super::permission::{SystemAudioPermissionReader, SystemAudioTapEvidence};
use super::tap_probe::SystemAudioTapStatus;
use crate::native::{
    Aggregate, AggregateOptions, IoProc, ProcessListListener, ProcessTap, TapDescription, TapFormat,
    audio_process_objects, audio_process_pid,
};
use crate::stream::{CallbackQueue, media_queue};
use trail_screen_recording::{ScreenAudioPcmBlock, ScreenAudioSampleFormat, ScreenVideoSoundTrack};

/// One tap, the private aggregate that reads it and the IOProc on that aggregate. Fields stay
/// empty for the steps not reached, so `destroy` takes a half-built chain.
struct Chain {
    description: TapDescription,
    tap: Option<ProcessTap>,
    aggregate: Option<Aggregate>,
    proc: Option<IoProc>,
}

impl Chain {
    fn stop_device(&self) {
        if let Some(proc) = &self.proc {
            log_step(proc.stop(), "device-stop");
        }
    }

    /// Destroys the stopped chain's IOProc, aggregate and tap, in that order.
    fn destroy(self) {
        if let Some(proc) = self.proc {
            log_step(proc.destroy(), "destroy-ioproc");
        }
        if let Some(aggregate) = self.aggregate {
            log_step(aggregate.destroy(), "destroy-aggregate");
        }
        if let Some(tap) = self.tap {
            log_step(tap.destroy(), "destroy-tap");
        }
    }
}

#[derive(Default)]
struct State {
    udid: String,
    sink: Option<Arc<dyn ScreenVideoSoundTrack>>,
    chain: Option<Chain>,
    listener: Option<ProcessListListener>,
    simulator_root: Option<i32>,
    followed: HashSet<u32>,
    started: bool,
    stopped: bool,
    /// The running chain was set up and its device started: what it heard says something about the
    /// permission.
    listened: bool,
}

struct Shared {
    control: CallbackQueue,
    io: CallbackQueue,
    /// Only locked on the control queue.
    state: Mutex<State>,
    /// Set on the io queue, read on the control queue after the IOProc stopped.
    heard_sound: Arc<AtomicBool>,
}

struct TapFailure {
    step: &'static str,
    status: i32,
    /// Creating the tap failed with the status macOS gives when System Audio Recording is refused.
    is_permission: bool,
}

impl TapFailure {
    fn new(step: &'static str, status: i32) -> Self {
        Self { step, status, is_permission: false }
    }
}

pub struct IosSimulatorAudioTap {
    shared: Arc<Shared>,
}

impl Default for IosSimulatorAudioTap {
    fn default() -> Self {
        Self::new()
    }
}

impl IosSimulatorAudioTap {
    pub fn new() -> Self {
        Self {
            shared: Arc::new(Shared {
                control: media_queue("dev.trail.ios-simulator.audio-tap.control"),
                io: media_queue("dev.trail.ios-simulator.audio-tap.io"),
                state: Mutex::default(),
                heard_sound: Arc::new(AtomicBool::new(false)),
            }),
        }
    }

    /// Begins taking the simulator's sound into `sink`. Never fails: every failure ends in the
    /// sink's `abandon`.
    pub fn start(&self, udid: &str, sink: Arc<dyn ScreenVideoSoundTrack>) {
        let shared = self.shared.clone();
        let udid = udid.to_owned();
        self.shared.control.exec_async(move || shared.start(udid, sink));
    }

    /// Stops the IOProc, drains what it already queued into the sink and destroys the aggregate
    /// device and the tap. Idempotent. Call it before the sink's `finish`, so the last blocks are
    /// in.
    pub async fn stop(&self) {
        let (sender, receiver) = oneshot::channel();
        let shared = self.shared.clone();
        self.shared.control.exec_async(move || {
            shared.stop();
            // A caller that stopped waiting dropped the other end.
            let _ = sender.send(());
        });
        // The queue runs every block it was given, so the sender is never dropped unused.
        let _ = receiver.await;
    }
}

impl Drop for IosSimulatorAudioTap {
    fn drop(&mut self) {
        // A tap nobody stopped must not keep listening.
        let shared = self.shared.clone();
        self.shared.control.exec_async(move || {
            let mut state = shared.lock();
            state.stopped = true;
            shared.teardown(&mut state);
        });
    }
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the state consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn start(self: &Arc<Self>, udid: String, sink: Arc<dyn ScreenVideoSoundTrack>) {
        let mut state = self.lock();
        if state.started || state.stopped {
            return;
        }
        state.started = true;
        state.udid = udid;
        state.sink = Some(sink.clone());
        if let Err(error) = SystemAudioRecordingEnvironment::assert_allowed() {
            LOG.debug(
                "Simulator sound not recorded: the system audio gate is closed",
                &[("cause", LogValue::error(&error))],
            );
            sink.abandon(ScreenVideoSoundUnavailableReason::SoundSettingOff);
            return;
        }
        if let Err(failure) = self.set_up(&mut state, &sink) {
            LOG.error(
                "Simulator sound tap failed",
                &[("step", LogValue::public(failure.step)), ("status", LogValue::public(failure.status))],
            );
            if failure.is_permission
                && let Some(intent) = SystemAudioRecordingEnvironment::current()
            {
                intent.report(SystemAudioPermission::Denied);
            }
            self.teardown(&mut state);
            sink.abandon(if failure.is_permission {
                ScreenVideoSoundUnavailableReason::PermissionDenied
            } else {
                ScreenVideoSoundUnavailableReason::CaptureFailed
            });
        }
    }

    fn stop(&self) {
        let mut state = self.lock();
        let first_stop = !state.stopped;
        state.stopped = true;
        self.teardown(&mut state);
        if first_stop {
            self.settle_permission(&state);
        }
    }

    /// After the last block: reports what the recording proved about the permission, and drops a
    /// track that is macOS's zeros instead of the simulator's silence.
    fn settle_permission(&self, state: &State) {
        let Some(sink) = state.sink.as_ref().filter(|_| state.listened) else { return };
        let heard = self.heard_sound.load(Ordering::Acquire);
        let on_record = SystemAudioPermissionReader::read();
        if let Some(proved) = SystemAudioTapEvidence::permission(heard, on_record)
            && let Some(intent) = SystemAudioRecordingEnvironment::current()
        {
            intent.report(proved);
        }
        if !SystemAudioTapEvidence::is_refusal(heard, on_record) {
            return;
        }
        LOG.error("Simulator sound is only zeros: macOS has not granted System Audio Recording", &[]);
        sink.abandon(ScreenVideoSoundUnavailableReason::PermissionDenied);
    }

    fn set_up(self: &Arc<Self>, state: &mut State, sink: &Arc<dyn ScreenVideoSoundTrack>) -> Result<(), TapFailure> {
        let objects = simulator_audio_objects(&mut state.simulator_root, &state.udid);
        state.followed = objects.iter().copied().collect();

        // Follow simulator processes that start (or stop playing) after the tap exists.
        let weak: Weak<Self> = Arc::downgrade(self);
        let listener = ProcessListListener::add(&self.control, move || {
            if let Some(shared) = weak.upgrade() {
                shared.process_list_changed();
            }
        })
        .map_err(|status| TapFailure::new("add-listener", status))?;
        state.listener = Some(listener);

        let description = TapDescription::new(&objects, &tap_name(&state.udid), None);
        let chain = state.chain.insert(self.make_chain(description, sink)?);
        if let Some(proc) = &chain.proc {
            proc.start().map_err(|status| TapFailure::new("device-start", status))?;
        }
        state.listened = true;
        LOG.debug("Simulator sound tap started", &[("processes", LogValue::public(objects.len()))]);
        Ok(())
    }

    /// Creates the tap, a private aggregate with only that tap and an IOProc feeding `sink`; the
    /// device is not started. On failure whatever it created is destroyed before it returns.
    fn make_chain(
        &self,
        description: TapDescription,
        sink: &Arc<dyn ScreenVideoSoundTrack>,
    ) -> Result<Chain, TapFailure> {
        let mut chain = Chain { description, tap: None, aggregate: None, proc: None };
        match self.fill_chain(&mut chain, sink) {
            Ok(()) => Ok(chain),
            Err(failure) => {
                chain.destroy();
                Err(failure)
            }
        }
    }

    fn fill_chain(&self, chain: &mut Chain, sink: &Arc<dyn ScreenVideoSoundTrack>) -> Result<(), TapFailure> {
        // Only macOS's own refusal status counts as a permission failure.
        let tap = ProcessTap::create(&chain.description).map_err(|status| TapFailure {
            step: "create-tap",
            status,
            is_permission: SystemAudioTapStatus::is_permission_refusal(status),
        })?;
        let format = chain.tap.insert(tap).format().map_err(|status| TapFailure::new("tap-format", status))?;
        let unsupported = kAudioHardwareUnsupportedOperationError;
        let layout = Layout::of(&format).ok_or_else(|| TapFailure::new("tap-format-unsupported", unsupported))?;
        if layout.sample_rate == 0 || layout.channels == 0 {
            return Err(TapFailure::new("tap-format-empty", unsupported));
        }
        let options = AggregateOptions {
            name: "Trail device audio",
            uid: &uuid::Uuid::new_v4().to_string(),
            compensate_drift: true,
        };
        let aggregate = Aggregate::create(&options, &chain.description)
            .map_err(|status| TapFailure::new("create-aggregate", status))?;
        let aggregate = chain.aggregate.insert(aggregate);
        let heard = self.heard_sound.clone();
        let sink = sink.clone();
        let proc = IoProc::create(aggregate, &self.io, move |buffers, host_nanoseconds| {
            let Some(samples) = layout.interleave(buffers) else { return };
            if !heard.load(Ordering::Relaxed) && SystemAudioTapEvidence::has_sound(&samples, layout.format) {
                heard.store(true, Ordering::Release);
            }
            sink.append_pcm(ScreenAudioPcmBlock {
                samples: Bytes::from(samples),
                format: layout.format,
                sample_rate: layout.sample_rate,
                channels: layout.channels,
                host_nanoseconds,
            });
        })
        .map_err(|status| TapFailure::new("create-ioproc", status))?;
        chain.proc = Some(proc);
        Ok(())
    }

    fn teardown(&self, state: &mut State) {
        if let Some(listener) = state.listener.take() {
            log_step(listener.remove(&self.control), "remove-listener");
        }
        if let Some(chain) = &state.chain {
            chain.stop_device();
        }
        // The IOProc is stopped: whatever it already queued reaches the sink before the caller
        // finishes the file.
        self.io.exec_sync(|| {});
        if let Some(chain) = state.chain.take() {
            chain.destroy();
        }
    }

    fn process_list_changed(self: &Arc<Self>) {
        let mut state = self.lock();
        let state = &mut *state;
        if state.stopped {
            return;
        }
        let (Some(sink), Some(chain)) = (state.sink.clone(), state.chain.as_mut()) else { return };
        let objects = simulator_audio_objects(&mut state.simulator_root, &state.udid);
        if objects.iter().copied().collect::<HashSet<_>>() == state.followed {
            return;
        }
        // A fresh description with the same identity: the running aggregate keeps reading the same
        // tap.
        let updated = TapDescription::new(&objects, &tap_name(&state.udid), Some(&chain.description));
        let Some(tap) = &chain.tap else { return };
        match tap.set_description(&updated) {
            Ok(()) => {
                chain.description = updated;
                state.followed = objects.iter().copied().collect();
                LOG.debug("Simulator sound tap followed", &[("processes", LogValue::public(objects.len()))]);
            }
            Err(status) => {
                LOG.debug(
                    "Simulator sound tap refused the new process list; rebuilding it",
                    &[("processes", LogValue::public(objects.len())), ("status", LogValue::public(status))],
                );
                self.rebuild(state, &objects, &sink);
            }
        }
    }

    /// Replaces the running chain with one on `processes`: the new chain is built first, then the
    /// old device stops and the new one starts, so the gap is only the switch.
    fn rebuild(&self, state: &mut State, processes: &[u32], sink: &Arc<dyn ScreenVideoSoundTrack>) {
        let description = TapDescription::new(processes, &tap_name(&state.udid), None);
        let next = match self.make_chain(description, sink) {
            Ok(next) => next,
            Err(failure) => return self.end_track(state, failure.step, failure.status, sink),
        };
        if let Some(previous) = &state.chain {
            previous.stop_device();
        }
        let started = next.proc.as_ref().map_or(Err(kAudioHardwareUnspecifiedError), IoProc::start);
        if let Err(status) = started {
            next.destroy();
            // The old chain is stopped too: nothing is listening any more.
            self.io.exec_sync(|| {});
            if let Some(previous) = state.chain.take() {
                previous.destroy();
            }
            return self.end_track(state, "device-start", status, sink);
        }
        if let Some(previous) = state.chain.replace(next) {
            previous.destroy();
        }
        state.followed = processes.iter().copied().collect();
        LOG.debug("Simulator sound tap rebuilt", &[("processes", LogValue::public(processes.len()))]);
    }

    /// The track can no longer follow the device: logs why and ends it, keeping what was recorded.
    fn end_track(&self, state: &mut State, step: &'static str, status: i32, sink: &Arc<dyn ScreenVideoSoundTrack>) {
        LOG.error(
            "Simulator sound tap could not follow the device's processes; the sound track ends here",
            &[("step", LogValue::public(step)), ("status", LogValue::public(status))],
        );
        self.teardown(state);
        sink.mark_interrupted();
    }
}

fn tap_name(udid: &str) -> String {
    format!("Trail device audio {udid}")
}

fn log_step(result: Result<(), i32>, step: &'static str) {
    if let Err(status) = result {
        LOG.debug(
            "Simulator sound tap teardown step failed",
            &[("step", LogValue::public(step)), ("status", LogValue::public(status))],
        );
    }
}

/// How the tap's buffers lie.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Layout {
    format: ScreenAudioSampleFormat,
    sample_rate: u32,
    channels: u32,
    interleaved: bool,
}

impl Layout {
    fn of(format: &TapFormat) -> Option<Self> {
        if format.format_id != kAudioFormatLinearPCM {
            return None;
        }
        let sample = if format.flags & kAudioFormatFlagIsFloat != 0 && format.bits_per_channel == 32 {
            ScreenAudioSampleFormat::Float32
        } else if format.flags & kAudioFormatFlagIsSignedInteger != 0 && format.bits_per_channel == 16 {
            ScreenAudioSampleFormat::Int16
        } else {
            return None;
        };
        Some(Self {
            format: sample,
            sample_rate: format.sample_rate.round().max(0.0) as u32,
            channels: format.channels,
            interleaved: format.flags & kAudioFormatFlagIsNonInterleaved == 0,
        })
    }

    /// The block's samples as interleaved frames.
    fn interleave(&self, buffers: &[&[u8]]) -> Option<Vec<u8>> {
        let first = *buffers.first().filter(|first| !first.is_empty())?;
        if self.interleaved {
            return Some(first.to_vec());
        }
        // One buffer per channel.
        let channels = self.channels as usize;
        if buffers.len() != channels {
            return None;
        }
        let width = self.format.bytes_per_sample();
        let frames = first.len() / width;
        let mut samples = vec![0; frames * channels * width];
        for (channel, source) in buffers.iter().enumerate().filter(|(_, source)| source.len() / width >= frames) {
            for (frame, sample) in source.chunks_exact(width).take(frames).enumerate() {
                let start = (frame * channels + channel) * width;
                samples[start..start + width].copy_from_slice(sample);
            }
        }
        Some(samples)
    }
}

/// The Core Audio process objects of the simulator's process tree. `root` is looked up again while
/// unknown (the simulator may boot after the recording starts) and when it is no longer that
/// simulator's `launchd_sim` (the simulator restarted).
fn simulator_audio_objects(root: &mut Option<i32>, udid: &str) -> Vec<u32> {
    if root.is_some_and(|current| !HostProcesses::is_launchd_sim(current, udid)) {
        *root = None;
    }
    if root.is_none() {
        *root = HostProcesses::launchd_sim(udid);
    }
    let Some(root) = *root else { return Vec::new() };
    let tree = descendants(root);
    audio_process_objects()
        .into_iter()
        .filter(|object| audio_process_pid(*object).is_some_and(|pid| tree.contains(&pid)))
        .collect()
}

fn descendants(root: i32) -> HashSet<i32> {
    let mut children: HashMap<i32, Vec<i32>> = HashMap::new();
    for pid in HostProcesses::all() {
        if let Some(parent) = HostProcesses::parent(pid) {
            children.entry(parent).or_default().push(pid);
        }
    }
    let mut result = HashSet::new();
    let mut stack = vec![root];
    while let Some(pid) = stack.pop() {
        if result.insert(pid)
            && let Some(spawned) = children.get(&pid)
        {
            stack.extend(spawned);
        }
    }
    result
}
