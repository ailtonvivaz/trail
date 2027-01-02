use std::ffi::c_int;
use std::os::fd::{AsRawFd as _, BorrowedFd};
use std::path::Path;
use std::sync::{Mutex, PoisonError};

use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{msg_send, sel};
use objc2_foundation::{NSArray, NSDictionary, NSError, NSNumber, NSString};
use tokio::sync::oneshot;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::block_signature::IntBlock;
use super::object::{PlatformObject, error_domain, pooled};
use super::processes::process_identity;
use super::send_signal;
use crate::LOG;
use crate::boot_identity::HostProcessIdentity;
use crate::command::SimulatorCommandTermination;

unsafe extern "C" {
    fn dispatch_get_global_queue(identifier: isize, flags: usize) -> *mut AnyObject;
}

/// The descriptors a program of a simulator starts with. They stay the caller's.
pub struct GuestProcessStreams<'a> {
    pub input: BorrowedFd<'a>,
    pub output: BorrowedFd<'a>,
    pub error: BorrowedFd<'a>,
}

/// A running program of a simulator: a process of this Mac that the simulator's `launchd_sim`
/// started. Dropping it before it ended kills it.
#[derive(Debug)]
pub struct GuestProcess {
    /// `None` once it ended, or when it was gone before it could be looked at.
    identity: Option<HostProcessIdentity>,
    ended: oneshot::Receiver<c_int>,
}

impl GuestProcess {
    /// Waits for the end of the program.
    pub async fn ended(&mut self) -> TrailResult<SimulatorCommandTermination> {
        let status = (&mut self.ended).await.map_err(|_| {
            TrailError::new(TrailErrorCode::DeviceNotReady, "CoreSimulator lost a program it started.").retryable(true)
        })?;
        self.identity = None;
        Ok(if libc::WIFEXITED(status) {
            SimulatorCommandTermination::Exited(libc::WEXITSTATUS(status))
        } else {
            SimulatorCommandTermination::Signaled(libc::WTERMSIG(status))
        })
    }
}

impl Drop for GuestProcess {
    fn drop(&mut self) {
        // The id alone may already be another process's.
        if let Some(identity) = self.identity
            && process_identity(identity.pid) == Some(identity)
            && let Ok(pid) = u32::try_from(identity.pid)
            && let Err(error) = send_signal(pid, libc::SIGKILL)
        {
            LOG.debug("Could not end a program of a Simulator", &[("cause", trail_logging::LogValue::error(&error))]);
        }
    }
}

/// Starts `executable`, a file of the simulator's own system, as `simctl spawn` does and without
/// its process. It blocks on the CoreSimulator service until the program is running.
pub fn start_guest_process(
    device: &PlatformObject,
    executable: &Path,
    arguments: &[String],
    streams: &GuestProcessStreams<'_>,
) -> TrailResult<GuestProcess> {
    let start = sel!(spawnWithPath:options:terminationQueue:terminationHandler:error:);
    if !device.responds_to(start) {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "CoreSimulator does not start programs in a simulator.",
        ));
    }
    let (sender, ended) = oneshot::channel();
    let sender = Mutex::new(Some(sender));
    pooled(|| {
        let path = NSString::from_str(&executable.to_string_lossy());
        let line: Vec<Retained<NSString>> = std::iter::once(path.clone())
            .chain(arguments.iter().map(|argument| NSString::from_str(argument)))
            .collect();
        let line = NSArray::from_retained_slice(&line);
        let descriptor = |stream: BorrowedFd<'_>| NSNumber::new_i32(stream.as_raw_fd());
        let (input, output, error) = (descriptor(streams.input), descriptor(streams.output), descriptor(streams.error));
        let options = NSDictionary::<NSString, AnyObject>::from_slices(
            &[
                &*NSString::from_str("arguments"),
                &*NSString::from_str("stdin"),
                &*NSString::from_str("stdout"),
                &*NSString::from_str("stderr"),
            ],
            &[line.as_ref(), input.as_ref(), output.as_ref(), error.as_ref()],
        );
        let handler: RcBlock<dyn Fn(c_int)> = RcBlock::with_encoding::<_, _, _, IntBlock>(move |status: c_int| {
            if let Some(sender) = sender.lock().unwrap_or_else(PoisonError::into_inner).take() {
                // Nobody may be waiting any more.
                let _ = sender.send(status);
            }
        });
        let mut failure: Option<Retained<NSError>> = None;
        // SAFETY: the device answers the selector, checked above. It takes a path, a dictionary, a
        // dispatch queue (a global one, which is never released), a block called once with the
        // status `waitpid` gives, and an error out-pointer, and returns a process id. It copies the
        // block and duplicates the descriptors before it returns.
        let pid: c_int = unsafe {
            msg_send![
                device.as_object(),
                spawnWithPath: &*path,
                options: &*options,
                terminationQueue: dispatch_get_global_queue(0, 0),
                terminationHandler: &*handler,
                error: &mut failure
            ]
        };
        if pid > 0 {
            return Ok(GuestProcess { identity: process_identity(pid), ended });
        }
        Err(TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "CoreSimulator could not start a program in the simulator.",
        )
        .retryable(true)
        .detail("cause", error_domain(failure.as_deref()))
        .detail("code", failure.map_or(0, |error| error.code()).to_string()))
    })
}
