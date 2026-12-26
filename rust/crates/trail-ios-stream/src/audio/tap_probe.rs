//! Makes macOS ask for System Audio Recording at the moment of the gesture, and reports the
//! answer.
//!
//! Creating a tap asks nothing: macOS decides when a device that reads the tap starts. So the
//! probe starts a private tap of no process at all (it captures nothing), waits for the answer and
//! destroys it. The outcome is what macOS has on record, never the success of the Core Audio
//! calls: those succeed without the permission too.

use std::time::{Duration, Instant};

use objc2_core_audio::kAudioHardwareIllegalOperationError;
use trail_device::SystemAudioPermission;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use super::permission::SystemAudioPermissionReader;
use crate::native::{Aggregate, AggregateOptions, IoProc, ProcessTap, TapDescription};
use crate::stream::media_queue;

/// How long the person has to answer the prompt before the gesture reports not determined. A later
/// answer is seen by the next recording.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(30);

/// The one place that says which tap creation status means "macOS refused System Audio
/// Recording". Apple does not document it; the illegal-operation error is the only status treated
/// as a refusal. Any other status is a failure of another kind, logged with its value and never
/// latched as denied. macOS usually does not refuse here at all: the tap works and delivers zeros.
pub struct SystemAudioTapStatus;

impl SystemAudioTapStatus {
    pub fn is_permission_refusal(status: i32) -> bool {
        status == kAudioHardwareIllegalOperationError
    }
}

pub struct SystemAudioTapProbe;

impl SystemAudioTapProbe {
    /// Blocks until the prompt is answered or the timeout passes.
    pub fn run() -> SystemAudioPermission {
        // Already answered: nothing to ask.
        if let Some(on_record) = SystemAudioPermissionReader::read()
            && on_record != SystemAudioPermission::NotDetermined
        {
            return on_record;
        }
        let description = TapDescription::new(&[], "Trail permission probe", None);
        let tap = match ProcessTap::create(&description) {
            Ok(tap) => tap,
            Err(status) => {
                log_failure("create-tap", status);
                return if SystemAudioTapStatus::is_permission_refusal(status) {
                    SystemAudioPermission::Denied
                } else {
                    SystemAudioPermission::NotDetermined
                };
            }
        };
        let answer = Self::listen(&description);
        check(tap.destroy(), "destroy-tap");
        answer
    }

    fn listen(description: &TapDescription) -> SystemAudioPermission {
        let options = AggregateOptions {
            name: "Trail permission probe",
            uid: &uuid::Uuid::new_v4().to_string(),
            compensate_drift: false,
        };
        let aggregate = match Aggregate::create(&options, description) {
            Ok(aggregate) => aggregate,
            Err(status) => {
                log_failure("create-aggregate", status);
                return SystemAudioPermission::NotDetermined;
            }
        };
        let queue = media_queue("dev.trail.system-audio-probe");
        let answer = match IoProc::create(&aggregate, &queue, |_, _| {}) {
            Ok(proc) => {
                let answer = if check(proc.start(), "device-start") {
                    let answer = Self::wait_for_answer();
                    check(proc.stop(), "device-stop");
                    answer
                } else {
                    SystemAudioPermission::NotDetermined
                };
                check(proc.destroy(), "destroy-ioproc");
                answer
            }
            Err(status) => {
                log_failure("create-ioproc", status);
                SystemAudioPermission::NotDetermined
            }
        };
        check(aggregate.destroy(), "destroy-aggregate");
        answer
    }

    /// macOS tells nobody when the prompt is answered, so its record is read until it changes.
    /// Runs on the gesture's own thread.
    fn wait_for_answer() -> SystemAudioPermission {
        let deadline = Instant::now() + ANSWER_TIMEOUT;
        while Instant::now() < deadline {
            let Some(on_record) = SystemAudioPermissionReader::read() else {
                return SystemAudioPermission::NotDetermined;
            };
            if on_record != SystemAudioPermission::NotDetermined {
                return on_record;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        LOG.debug("System Audio Recording prompt not answered in time, or not shown", &[]);
        SystemAudioPermission::NotDetermined
    }
}

fn check(result: Result<(), i32>, step: &'static str) -> bool {
    match result {
        Ok(()) => true,
        Err(status) => {
            log_failure(step, status);
            false
        }
    }
}

fn log_failure(step: &'static str, status: i32) {
    LOG.debug(
        "System audio probe step failed",
        &[("step", LogValue::public(step)), ("status", LogValue::public(status))],
    );
}
