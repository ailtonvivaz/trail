//! XPC connections, and the recipe that reaches a simulator guest's service from the host.

use std::ffi::{CStr, CString, c_char, c_void};
use std::ptr::{NonNull, addr_of};

use block2::{Block, RcBlock};

use super::mach::{MachPort, lookup_simulator_service};
use super::xpc::{RawXpc, XpcDictionary, XpcObject, XpcType};
use trail_ios_toolchain::native::PlatformObject;

type Handler = Block<dyn Fn(RawXpc)>;

unsafe extern "C" {
    static _xpc_error_connection_invalid: u8;
    static _xpc_error_connection_interrupted: u8;

    fn xpc_connection_set_target_queue(connection: RawXpc, queue: *mut c_void);
    fn xpc_connection_set_event_handler(connection: RawXpc, handler: &Handler);
    fn xpc_connection_resume(connection: RawXpc);
    fn xpc_connection_cancel(connection: RawXpc);
    fn xpc_connection_send_message(connection: RawXpc, message: RawXpc);
    fn xpc_connection_send_message_with_reply(
        connection: RawXpc,
        message: RawXpc,
        reply_queue: *mut c_void,
        handler: &Handler,
    );

    fn dispatch_queue_create(label: *const c_char, attributes: *const c_void) -> *mut c_void;
    fn dispatch_release(object: *mut c_void);
}

/// What a connection hands to a handler.
#[derive(Debug)]
pub enum XpcEvent {
    Message(XpcObject),
    ConnectionInvalid,
    ConnectionInterrupted,
    OtherError,
}

fn event(raw: RawXpc) -> Option<XpcEvent> {
    let (invalid, interrupted) = (addr_of!(_xpc_error_connection_invalid), addr_of!(_xpc_error_connection_interrupted));
    if raw.cast_const().cast::<u8>() == invalid {
        return Some(XpcEvent::ConnectionInvalid);
    }
    if raw.cast_const().cast::<u8>() == interrupted {
        return Some(XpcEvent::ConnectionInterrupted);
    }
    // SAFETY: XPC passes a live object to its handlers; it is retained to outlive the call.
    let object = unsafe { XpcObject::retained(raw) }?;
    Some(if object.kind() == XpcType::Error { XpcEvent::OtherError } else { XpcEvent::Message(object) })
}

fn handler(on_event: impl Fn(XpcEvent) + Send + Sync + 'static) -> RcBlock<dyn Fn(RawXpc)> {
    RcBlock::new(move |raw: RawXpc| {
        if let Some(event) = event(raw) {
            on_event(event);
        }
    })
}

/// A serial dispatch queue.
struct Queue(NonNull<c_void>);

impl Queue {
    fn new(label: &str) -> Self {
        let label = CString::new(label.replace('\0', "")).unwrap_or_default();
        // SAFETY: a C string label and a null attribute, which makes a serial queue.
        let queue = unsafe { dispatch_queue_create(label.as_ptr(), std::ptr::null()) };
        Self(NonNull::new(queue).expect("libdispatch created a queue"))
    }
}

impl Drop for Queue {
    fn drop(&mut self) {
        // SAFETY: gives back the reference of the create call; the connection holds its own.
        unsafe { dispatch_release(self.0.as_ptr()) }
    }
}

/// A connection that has not been resumed yet.
pub struct SuspendedXpcConnection(XpcObject);

impl SuspendedXpcConnection {
    /// Sets the queue and the event handler, then resumes.
    pub fn resume(self, label: &str, on_event: impl Fn(XpcEvent) + Send + Sync + 'static) -> XpcConnection {
        let queue = Queue::new(label);
        let block = handler(on_event);
        // SAFETY: the connection is live and suspended; XPC copies the handler block.
        unsafe {
            xpc_connection_set_target_queue(self.0.raw(), queue.0.as_ptr());
            xpc_connection_set_event_handler(self.0.raw(), &block);
            xpc_connection_resume(self.0.raw());
        }
        XpcConnection { object: self.0, queue }
    }
}

/// A resumed connection, cancelled when dropped.
pub struct XpcConnection {
    object: XpcObject,
    queue: Queue,
}

// SAFETY: XPC connections and dispatch queues take calls from any thread.
unsafe impl Send for XpcConnection {}
// SAFETY: as above.
unsafe impl Sync for XpcConnection {}

impl XpcConnection {
    pub fn send(&self, message: &XpcObject) {
        // SAFETY: both objects are live.
        unsafe { xpc_connection_send_message(self.object.raw(), message.raw()) }
    }

    /// `on_reply` runs once on the connection's queue, with the reply or the connection's error.
    pub fn send_with_reply(&self, message: &XpcObject, on_reply: impl Fn(XpcEvent) + Send + Sync + 'static) {
        let block = handler(on_reply);
        // SAFETY: the objects and the queue are live; XPC copies the handler block.
        unsafe {
            xpc_connection_send_message_with_reply(self.object.raw(), message.raw(), self.queue.0.as_ptr(), &block);
        }
    }

    /// Answers a received message, filled in by `fill`. Nothing happens for one that expects no
    /// reply.
    pub fn reply(&self, message: &XpcObject, fill: &mut dyn FnMut(&mut XpcDictionary)) {
        let Some(mut reply) = XpcDictionary::reply_to(message) else { return };
        fill(&mut reply);
        self.send(&reply.build());
    }

    pub fn cancel(&self) {
        // SAFETY: the connection is live; cancelling twice is allowed.
        unsafe { xpc_connection_cancel(self.object.raw()) }
    }
}

impl Drop for XpcConnection {
    fn drop(&mut self) {
        self.cancel();
    }
}

/// The exported function `name` of this process.
fn symbol(name: &CStr) -> Option<NonNull<c_void>> {
    // SAFETY: a C string name searched in the images already loaded.
    NonNull::new(unsafe { libc::dlsym(libc::RTLD_DEFAULT, name.as_ptr()) })
}

/// Why a simulator connection could not be made.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SimulatorConnectionFailure {
    SymbolsMissing,
    LookupUnavailable,
    /// The guest publishes no such service; the text names the error's domain and code.
    NotPublished(String),
    NotCreated,
}

/// A suspended host connection to `service` in the booted simulator `device` (a CoreSimulator
/// `SimDevice`): the service's Mach port from `lookup:error:`, wrapped by
/// `xpc_endpoint_create_mach_port_4sim` and marked with `xpc_connection_enable_sim2host_4sim`.
/// Recipe from idb `FBSimulatorControl/XPC/SimulatorXPCConnection.swift` (MIT, Meta).
pub fn connect_simulator_service(
    device: &PlatformObject,
    service: &str,
) -> Result<SuspendedXpcConnection, SimulatorConnectionFailure> {
    type EndpointFromPort = unsafe extern "C" fn(MachPort, u64, u64) -> RawXpc;
    type ConnectionFromEndpoint = unsafe extern "C" fn(RawXpc) -> RawXpc;
    type EnableSim2Host = unsafe extern "C" fn(RawXpc);

    let (Some(endpoint_symbol), Some(connection_symbol), Some(sim2host_symbol)) = (
        symbol(c"xpc_endpoint_create_mach_port_4sim"),
        symbol(c"xpc_connection_create_from_endpoint"),
        symbol(c"xpc_connection_enable_sim2host_4sim"),
    ) else {
        return Err(SimulatorConnectionFailure::SymbolsMissing);
    };
    let port = lookup_simulator_service(device, service)?;
    // SAFETY: the symbols are libxpc's functions of these signatures. Both create functions
    // return +1 or null; the endpoint consumes the send right of the lookup.
    unsafe {
        let endpoint_from_port: EndpointFromPort = std::mem::transmute(endpoint_symbol.as_ptr());
        let connection_from_endpoint: ConnectionFromEndpoint = std::mem::transmute(connection_symbol.as_ptr());
        let enable_sim2host: EnableSim2Host = std::mem::transmute(sim2host_symbol.as_ptr());
        let endpoint =
            XpcObject::owned(endpoint_from_port(port, 0, 0)).ok_or(SimulatorConnectionFailure::NotCreated)?;
        let connection =
            XpcObject::owned(connection_from_endpoint(endpoint.raw())).ok_or(SimulatorConnectionFailure::NotCreated)?;
        enable_sim2host(connection.raw());
        Ok(SuspendedXpcConnection(connection))
    }
}

/// A connection to a listener endpoint.
#[cfg(test)]
pub(super) fn connection_to_endpoint(endpoint: &XpcObject) -> SuspendedXpcConnection {
    unsafe extern "C" {
        fn xpc_connection_create_from_endpoint(endpoint: RawXpc) -> RawXpc;
    }
    // SAFETY: a live endpoint; the function returns +1.
    let connection = unsafe { XpcObject::owned(xpc_connection_create_from_endpoint(endpoint.raw())) };
    SuspendedXpcConnection(connection.expect("a connection to the endpoint"))
}
