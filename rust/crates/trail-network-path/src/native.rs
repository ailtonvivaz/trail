//! `nw_path_monitor` of Network.framework.
#![allow(unsafe_code)]

use std::ffi::c_void;
use std::ptr::NonNull;

use block2::{Block, RcBlock};
use dispatch2::DispatchQueue;
use trail_base::{Buffering, EventStream, event_stream};

/// `nw_path_status_satisfied`.
const SATISFIED: i32 = 1;

#[link(name = "Network", kind = "framework")]
unsafe extern "C" {
    fn nw_path_monitor_create() -> *mut c_void;
    fn nw_path_monitor_set_update_handler(monitor: *mut c_void, handler: &Block<dyn Fn(*mut c_void)>);
    fn nw_path_monitor_set_queue(monitor: *mut c_void, queue: &DispatchQueue);
    fn nw_path_monitor_start(monitor: *mut c_void);
    fn nw_path_monitor_cancel(monitor: *mut c_void);
    fn nw_path_get_status(path: *mut c_void) -> i32;
    fn nw_release(object: *mut c_void);
}

/// One monitor, cancelled and released when dropped.
struct PathMonitor(NonNull<c_void>);

// SAFETY: Network.framework objects may be used and released from any thread.
unsafe impl Send for PathMonitor {}

impl Drop for PathMonitor {
    fn drop(&mut self) {
        // SAFETY: the pointer is the +1 reference `nw_path_monitor_create` gave, released once. The
        // framework keeps its own reference until the cancellation is over.
        unsafe {
            nw_path_monitor_cancel(self.0.as_ptr());
            nw_release(self.0.as_ptr());
        }
    }
}

pub(crate) fn reachability() -> Option<EventStream<bool>> {
    // SAFETY: takes nothing and returns a +1 reference, or null.
    let monitor = PathMonitor(NonNull::new(unsafe { nw_path_monitor_create() })?);
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let updates = sender.clone();
    let handler = RcBlock::new(move |path: *mut c_void| {
        // SAFETY: the framework passes a path that lives for the length of the call.
        updates.send(unsafe { nw_path_get_status(path) } == SATISFIED);
    });
    let queue = DispatchQueue::new("app.vivaz.trail.platform-setup-network", None);
    // SAFETY: the monitor is live, and the framework copies the handler and retains the queue. The
    // handler and the queue are set before the start, as the framework requires.
    unsafe {
        nw_path_monitor_set_update_handler(monitor.0.as_ptr(), &handler);
        nw_path_monitor_set_queue(monitor.0.as_ptr(), &queue);
        nw_path_monitor_start(monitor.0.as_ptr());
    }
    sender.on_termination(move |_| drop(monitor));
    Some(stream)
}
