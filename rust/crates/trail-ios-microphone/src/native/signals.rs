//! What a simulator's recording is read from: Core Audio's process objects.

use std::cell::Cell;
use std::collections::HashMap;
use std::time::Duration;

use dispatch2::{DispatchQueue, DispatchRetained, DispatchTime};
use objc2_core_audio::{
    kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyProcessObjectList, kAudioProcessPropertyDevices,
    kAudioProcessPropertyIsRunning, kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyPID,
};
use trail_ios_guest::IosSimulatorProcessIdentity;
use trail_logging::LogValue;

use super::{
    PropertyListener, SYSTEM_OBJECT, address, default_input_device, executable_path, input_address, property_ids,
    property_u32,
};
use crate::{
    LOG, MicrophoneListenerCancel, MicrophoneSignal, MicrophoneSignalHandler, MicrophoneSignalSource,
    MicrophoneVerification, SimulatorMicrophoneActivity,
};

thread_local! {
    /// The queue this thread is delivering on, by address.
    static DELIVERING: Cell<usize> = const { Cell::new(0) };
}

fn delivering_on<R>(queue: usize, body: impl FnOnce() -> R) -> R {
    let previous = DELIVERING.replace(queue);
    let result = body();
    DELIVERING.set(previous);
    result
}

/// A borrow that crosses to the queue's thread while the caller waits for it.
struct Lent<T>(T);

// SAFETY: `exec_sync` runs the work to its end before the caller continues, so the borrow is used
// by one thread at a time.
unsafe impl<T> Send for Lent<T> {}

impl<T> Lent<T> {
    fn take(self) -> T {
        self.0
    }
}

pub(crate) struct HardwareSignals {
    queue: DispatchRetained<DispatchQueue>,
}

impl HardwareSignals {
    pub(crate) fn new() -> Self {
        Self { queue: DispatchQueue::new("trail.simulator.microphone.activity", None) }
    }

    fn identity(&self) -> usize {
        std::ptr::from_ref::<DispatchQueue>(&self.queue) as usize
    }
}

impl MicrophoneSignalSource for HardwareSignals {
    fn applications(&self, native_identifier: &str) -> Result<HashMap<u32, String>, i32> {
        let mut applications = HashMap::new();
        for process in property_ids(SYSTEM_OBJECT, address(kAudioHardwarePropertyProcessObjectList))? {
            let pid = match property_u32(process, address(kAudioProcessPropertyPID)) {
                Ok(pid) => pid.cast_signed(),
                Err(status) => {
                    LOG.debug("Audio process disappeared during discovery", &[("status", LogValue::public(status))]);
                    continue;
                }
            };
            let executable = executable_path(pid);
            if !SimulatorMicrophoneActivity::owns_executable(executable.as_deref(), native_identifier) {
                continue;
            }
            if let Some(application) = IosSimulatorProcessIdentity::bundle_identifier(pid) {
                applications.insert(process, application);
            }
        }
        Ok(applications)
    }

    fn default_input(&self) -> Result<Option<u32>, i32> {
        default_input_device()
    }

    fn is_running_input(&self, process: u32) -> Result<bool, i32> {
        property_u32(process, address(kAudioProcessPropertyIsRunningInput)).map(|running| running != 0)
    }

    fn input_devices(&self, process: u32) -> Result<Vec<u32>, i32> {
        property_ids(process, input_address(kAudioProcessPropertyDevices))
    }

    fn serialize(&self, body: &mut dyn FnMut()) {
        let identity = self.identity();
        if DELIVERING.get() == identity {
            body();
            return;
        }
        let lent = Lent(body);
        self.queue.exec_sync(move || {
            let body = lent.take();
            delivering_on(identity, body);
        });
    }

    fn schedule_verification(&self, verification: MicrophoneVerification, delay: Duration) {
        let identity = self.identity();
        let scheduled = DispatchTime::try_from(delay)
            .ok()
            .and_then(|when| {
                let work = move || delivering_on(identity, || verification.perform());
                self.queue.after(when, work).ok()
            })
            .is_some();
        if !scheduled {
            LOG.debug("Could not schedule a microphone activity read", &[]);
        }
    }

    fn listen(
        &self,
        signal: MicrophoneSignal,
        changed: MicrophoneSignalHandler,
    ) -> Result<MicrophoneListenerCancel, i32> {
        let (object, address) = match signal {
            MicrophoneSignal::Processes => (SYSTEM_OBJECT, address(kAudioHardwarePropertyProcessObjectList)),
            MicrophoneSignal::DefaultInput => (SYSTEM_OBJECT, address(kAudioHardwarePropertyDefaultInputDevice)),
            MicrophoneSignal::Running(process) => (process, address(kAudioProcessPropertyIsRunning)),
            MicrophoneSignal::RunningInput(process) => (process, address(kAudioProcessPropertyIsRunningInput)),
            MicrophoneSignal::InputDevices(process) => (process, input_address(kAudioProcessPropertyDevices)),
        };
        let identity = self.identity();
        let listener =
            PropertyListener::add(object, address, &self.queue, move || delivering_on(identity, || changed()))?;
        Ok(Box::new(move || drop(listener)))
    }
}
