//! The XPC connection into a simulator guest service: the service's Mach port from
//! `-[SimDevice lookup:error:]`, wrapped by the private `xpc_endpoint_create_mach_port_4sim` and
//! marked simulator-to-host with `xpc_connection_enable_sim2host_4sim` (without which the service
//! sees the peer but never a payload). Recipe from idb
//! `FBSimulatorControl/XPC/SimulatorXPCConnection.swift` (MIT, Meta).

use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use block2::{Block, RcBlock};
use objc2::rc::Retained;
use objc2::{msg_send, sel};
use objc2_foundation::{NSError, NSString};
use tokio::sync::oneshot;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_ios_toolchain::native::{PlatformObject, pooled};
use trail_logging::LogValue;

use super::xpc::{RawXpc, XpcObject};
use crate::dtuhid_channel::IosSimulatorDtuhidChannel;

type EndpointFromPort = unsafe extern "C" fn(u32, u64, u64) -> RawXpc;
type ConnectionFromEndpoint = unsafe extern "C" fn(RawXpc) -> RawXpc;
type EnableSim2Host = unsafe extern "C" fn(RawXpc);
type DispatchQueue = *mut c_void;

unsafe extern "C" {
    fn dispatch_queue_create(label: *const c_char, attributes: *const c_void) -> DispatchQueue;
    fn dispatch_release(object: DispatchQueue);
    fn xpc_connection_set_target_queue(connection: RawXpc, queue: DispatchQueue);
    fn xpc_connection_set_event_handler(connection: RawXpc, handler: &Block<dyn Fn(RawXpc)>);
    fn xpc_connection_resume(connection: RawXpc);
    fn xpc_connection_cancel(connection: RawXpc);
    fn xpc_connection_send_message(connection: RawXpc, message: RawXpc);
    fn xpc_connection_send_barrier(connection: RawXpc, barrier: &Block<dyn Fn()>);
    fn xpc_connection_send_message_with_reply(
        connection: RawXpc,
        message: RawXpc,
        queue: DispatchQueue,
        handler: &Block<dyn Fn(RawXpc)>,
    );
}

#[derive(Default)]
struct State {
    activated: bool,
    invalidated: bool,
}

struct Queue(DispatchQueue);

// SAFETY: dispatch queues are thread safe.
unsafe impl Send for Queue {}
// SAFETY: as above.
unsafe impl Sync for Queue {}

impl Drop for Queue {
    fn drop(&mut self) {
        // SAFETY: the wrapper owns the reference `dispatch_queue_create` returned.
        unsafe { dispatch_release(self.0) }
    }
}

/// Live channel to one guest service.
pub(crate) struct IosSimulatorXpcChannel {
    /// XPC connections support concurrent sends and cancellation.
    connection: XpcObject,
    queue: Queue,
    state: Arc<Mutex<State>>,
}

fn locked(state: &Mutex<State>) -> std::sync::MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

fn default_symbol(name: &CStr) -> Option<*mut c_void> {
    // SAFETY: a valid C string looked up in the images already loaded.
    let symbol = unsafe { libc::dlsym(libc::RTLD_DEFAULT, name.as_ptr()) };
    (!symbol.is_null()).then_some(symbol)
}

fn invalidated() -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator HID connection was invalidated.").retryable(true)
}

impl IosSimulatorXpcChannel {
    /// Blocks on the CoreSimulator service.
    pub(crate) fn connect(device: &PlatformObject, service: &str, label: &str) -> TrailResult<Self> {
        let (Some(endpoint_symbol), Some(connection_symbol), Some(sim2host_symbol)) = (
            default_symbol(c"xpc_endpoint_create_mach_port_4sim"),
            default_symbol(c"xpc_connection_create_from_endpoint"),
            default_symbol(c"xpc_connection_enable_sim2host_4sim"),
        ) else {
            return Err(TrailError::new(
                TrailErrorCode::InputUnsupported,
                "This macOS does not expose the simulator XPC endpoint symbols.",
            ));
        };
        let port = lookup(service, device)?;
        // SAFETY: each symbol is the libxpc function of that name, whose signature this is.
        let (endpoint_from_port, connection_from_endpoint, enable_sim2host) = unsafe {
            (
                std::mem::transmute::<*mut c_void, EndpointFromPort>(endpoint_symbol),
                std::mem::transmute::<*mut c_void, ConnectionFromEndpoint>(connection_symbol),
                std::mem::transmute::<*mut c_void, EnableSim2Host>(sim2host_symbol),
            )
        };
        let failed = || {
            TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator HID connection could not be created.")
                .retryable(true)
        };
        // SAFETY: the port is a send right the endpoint consumes; the create returns +1.
        let endpoint = unsafe { XpcObject::owned(endpoint_from_port(port, 0, 0)) }.ok_or_else(failed)?;
        // SAFETY: a live endpoint; the create returns +1.
        let connection = unsafe { XpcObject::owned(connection_from_endpoint(endpoint.raw())) }.ok_or_else(failed)?;
        // SAFETY: a connection that has not been resumed yet.
        unsafe { enable_sim2host(connection.raw()) };
        Ok(Self::resumed(connection, label))
    }

    fn resumed(connection: XpcObject, label: &str) -> Self {
        let label = CString::new(label).unwrap_or_default();
        // SAFETY: a C string label and no attributes make a serial queue.
        let queue = Queue(unsafe { dispatch_queue_create(label.as_ptr(), std::ptr::null()) });
        let state = Arc::new(Mutex::new(State::default()));
        let observed = Arc::clone(&state);
        let handler = RcBlock::new(move |event: RawXpc| {
            // SAFETY: XPC hands the handler a live object, borrowed for the call.
            let Some(event) = (unsafe { XpcObject::borrowed(event) }) else { return };
            if !event.is_error() {
                return;
            }
            let invalid = event.is_connection_invalid();
            {
                let mut current = locked(&observed);
                // XPC reconnects on the next send, but the daemon's services for this peer are gone.
                current.activated = false;
                if invalid {
                    current.invalidated = true;
                }
            }
            LOG.debug("dtuhidd connection event", &[("invalid", LogValue::public(invalid))]);
        });
        // SAFETY: the connection is live and suspended; XPC copies the handler block.
        unsafe {
            xpc_connection_set_target_queue(connection.raw(), queue.0);
            xpc_connection_set_event_handler(connection.raw(), &handler);
            xpc_connection_resume(connection.raw());
        }
        Self { connection, queue, state }
    }
}

impl Drop for IosSimulatorXpcChannel {
    fn drop(&mut self) {
        // SAFETY: cancelling a connection twice is allowed; it must not be released uncancelled.
        unsafe { xpc_connection_cancel(self.connection.raw()) }
    }
}

#[async_trait]
impl IosSimulatorDtuhidChannel for IosSimulatorXpcChannel {
    fn send(&self, message: &XpcObject) -> TrailResult<()> {
        if locked(&self.state).invalidated {
            return Err(invalidated());
        }
        // SAFETY: a live connection and message; the send retains the message.
        unsafe { xpc_connection_send_message(self.connection.raw(), message.raw()) };
        Ok(())
    }

    async fn send_barrier(&self) {
        let (sender, receiver) = oneshot::channel::<()>();
        {
            let sender = Mutex::new(Some(sender));
            let barrier = RcBlock::new(move || {
                if let Some(sender) = sender.lock().unwrap_or_else(PoisonError::into_inner).take() {
                    // The waiter may have gone away.
                    let _ = sender.send(());
                }
            });
            // SAFETY: a live connection; XPC copies the block.
            unsafe { xpc_connection_send_barrier(self.connection.raw(), &barrier) };
        }
        if receiver.await.is_err() {
            LOG.debug("The XPC send barrier was dropped without running", &[]);
        }
    }

    async fn request(&self, message: XpcObject, timeout: Duration) -> TrailResult<XpcObject> {
        if locked(&self.state).invalidated {
            return Err(invalidated());
        }
        let (sender, receiver) = oneshot::channel::<XpcObject>();
        {
            let sender = Mutex::new(Some(sender));
            let handler = RcBlock::new(move |reply: RawXpc| {
                // SAFETY: XPC hands the handler a live object, borrowed for the call.
                let reply = unsafe { XpcObject::borrowed(reply) };
                let sender = sender.lock().unwrap_or_else(PoisonError::into_inner).take();
                if let (Some(reply), Some(sender)) = (reply, sender) {
                    // The waiter may have timed out or gone away.
                    let _ = sender.send(reply);
                }
            });
            // SAFETY: a live connection, message and queue; XPC copies the block.
            unsafe {
                xpc_connection_send_message_with_reply(self.connection.raw(), message.raw(), self.queue.0, &handler);
            }
        }
        let unavailable = || {
            TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator HID service is unavailable.")
                .retryable(true)
        };
        match tokio::time::timeout(timeout, receiver).await {
            Ok(Ok(reply)) if !reply.is_error() => Ok(reply),
            Ok(_) => Err(unavailable()),
            Err(_) => {
                Err(TrailError::new(TrailErrorCode::Timeout, "The iOS Simulator HID service did not reply in time.")
                    .retryable(true))
            }
        }
    }

    fn needs_reactivation(&self) -> bool {
        !locked(&self.state).activated
    }

    fn mark_activated(&self) {
        locked(&self.state).activated = true;
    }

    fn cancel(&self) {
        locked(&self.state).invalidated = true;
        // SAFETY: a live connection; cancelling is thread safe and idempotent.
        unsafe { xpc_connection_cancel(self.connection.raw()) }
    }
}

fn lookup(service: &str, device: &PlatformObject) -> TrailResult<u32> {
    if !device.responds_to(sel!(lookup:error:)) {
        return Err(TrailError::new(
            TrailErrorCode::InputUnsupported,
            "CoreSimulator does not expose guest service lookup.",
        ));
    }
    pooled(|| {
        let service = NSString::from_str(service);
        let mut error: Option<Retained<NSError>> = None;
        // SAFETY: the device answers the selector, checked above; it takes a string and an error
        // out-pointer and returns a Mach port name.
        let port: u32 = unsafe { msg_send![device.as_object(), lookup: &*service, error: &mut error] };
        if port != 0 {
            return Ok(port);
        }
        let cause = error.map_or_else(|| "unknown".to_owned(), |e| format!("{}:{}", e.domain(), e.code()));
        Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator HID service is not published yet.")
            .retryable(true)
            .detail("cause", cause))
    })
}
