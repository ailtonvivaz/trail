//! Mach ports of a simulator guest, the orientation message and the host uptime.

use objc2::rc::Retained;
use objc2::{msg_send, sel};
use objc2_foundation::{NSError, NSString};
use trail_ios_toolchain::native::{PlatformObject, pooled};

use super::connection::SimulatorConnectionFailure;

/// `mach_port_t`.
pub type MachPort = u32;

/// `mach_msg_header_t`.
#[repr(C)]
struct MachMessageHeader {
    bits: u32,
    size: u32,
    remote_port: MachPort,
    local_port: MachPort,
    voucher_port: MachPort,
    id: i32,
}

unsafe extern "C" {
    fn mach_msg_send(message: *mut MachMessageHeader) -> i32;
}

/// The send right of the service `name` in the booted simulator `device`.
pub fn lookup_simulator_service(device: &PlatformObject, name: &str) -> Result<MachPort, SimulatorConnectionFailure> {
    if !device.responds_to(sel!(lookup:error:)) {
        return Err(SimulatorConnectionFailure::LookupUnavailable);
    }
    pooled(|| {
        let name = NSString::from_str(name);
        let mut error: Option<Retained<NSError>> = None;
        // SAFETY: the device answers the selector, checked above; it takes a string and an error
        // out-pointer and returns a port name.
        let port: MachPort = unsafe { msg_send![device.as_object(), lookup: &*name, error: &mut error] };
        if port != 0 {
            return Ok(port);
        }
        let cause = error.map_or_else(|| "unknown".to_owned(), |error| format!("{}:{}", error.domain(), error.code()));
        Err(SimulatorConnectionFailure::NotPublished(cause))
    })
}

/// Queues one Mach message made of `words`, whose first six are its header, to `port`. The error is
/// the `kern_return_t`.
pub fn send_mach_message(words: &[u32], port: MachPort) -> Result<(), i32> {
    let mut buffer = words.to_vec();
    if buffer.len() < 6 || buffer[1] as usize > buffer.len() * 4 {
        // `MACH_SEND_MSG_TOO_SMALL`.
        return Err(0x1000_0008);
    }
    buffer[2] = port;
    // SAFETY: the buffer starts with a header, is aligned for it and holds at least the size the
    // header declares, checked above. The message carries no descriptors or out-of-line memory.
    let result = unsafe { mach_msg_send(buffer.as_mut_ptr().cast()) };
    if result == 0 { Ok(()) } else { Err(result) }
}

/// Seconds of host uptime without sleep, on the Mach clock a simulator guest stamps its samples
/// with.
pub fn system_uptime() -> f64 {
    let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: the pointer is a valid `timespec`; this clock always exists on macOS.
    unsafe { libc::clock_gettime(libc::CLOCK_UPTIME_RAW, &mut time) };
    time.tv_sec as f64 + time.tv_nsec as f64 / 1_000_000_000.0
}
