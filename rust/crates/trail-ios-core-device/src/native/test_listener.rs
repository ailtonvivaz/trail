//! An anonymous XPC listener in this process, standing in for the guest.

use std::ffi::c_void;
use std::sync::{Arc, Mutex};

use block2::{Block, RcBlock};

use super::connection::{SuspendedXpcConnection, connection_to_endpoint};
use super::xpc::{RawXpc, XpcDictionary, XpcObject, XpcType};

type Handler = Block<dyn Fn(RawXpc)>;

unsafe extern "C" {
    fn xpc_connection_create(name: *const c_void, queue: *mut c_void) -> RawXpc;
    fn xpc_endpoint_create(connection: RawXpc) -> RawXpc;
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
    fn dispatch_queue_create(label: *const std::ffi::c_char, attributes: *const c_void) -> *mut c_void;
}

/// Answers a `read` request with `answered`, and a `stream` request with two pushes (each awaiting
/// its acknowledgement) and then the final reply. Records the flag of every acknowledgement.
pub struct XpcTestListener {
    listener: XpcObject,
    endpoint: XpcObject,
    acknowledgements: Arc<Mutex<Vec<bool>>>,
}

struct Peer {
    connection: XpcObject,
    queue: usize,
    recorded: Arc<Mutex<Vec<bool>>>,
}

impl Peer {
    fn send(&self, message: &XpcObject) {
        // SAFETY: both objects are live.
        unsafe { xpc_connection_send_message(self.connection.raw(), message.raw()) }
    }

    fn push(self: Arc<Self>, number: i64, reply: XpcObject, key: &'static str) {
        let event = XpcObject::dictionary([("n", XpcObject::int64(number))]);
        let peer = self.clone();
        let block = RcBlock::new(move |raw: RawXpc| {
            // SAFETY: XPC passes a live object to the handler.
            let Some(acknowledgement) = (unsafe { XpcObject::retained(raw) }) else { return };
            let cancel = acknowledgement.get(key).and_then(|value| value.as_bool()).unwrap_or(false);
            peer.recorded.lock().unwrap().push(cancel);
            if number == 1 {
                peer.clone().push(2, reply.clone(), key);
            } else {
                peer.send(&reply);
            }
        });
        // SAFETY: the objects and the queue are live; XPC copies the block.
        unsafe {
            xpc_connection_send_message_with_reply(
                self.connection.raw(),
                event.raw(),
                self.queue as *mut c_void,
                &block,
            );
        }
    }
}

impl XpcTestListener {
    pub fn new(acknowledgement_key: &'static str) -> Self {
        let acknowledgements = Arc::new(Mutex::new(Vec::new()));
        // SAFETY: a serial queue that lives as long as the test process.
        let queue = unsafe { dispatch_queue_create(c"test.coredevice.provider".as_ptr(), std::ptr::null()) } as usize;
        // SAFETY: a null name makes an anonymous listener, returned with +1.
        let listener = unsafe { XpcObject::owned(xpc_connection_create(std::ptr::null(), queue as *mut c_void)) }
            .expect("a listener");
        // SAFETY: a live listener; the endpoint is returned with +1.
        let endpoint = unsafe { XpcObject::owned(xpc_endpoint_create(listener.raw())) }.expect("an endpoint");
        let recorded = acknowledgements.clone();
        let accept = RcBlock::new(move |raw: RawXpc| {
            // SAFETY: XPC passes a live object to the handler.
            let Some(connection) = (unsafe { XpcObject::retained(raw) }) else { return };
            if connection.kind() != XpcType::Connection {
                return;
            }
            let peer = Arc::new(Peer { connection: connection.clone(), queue, recorded: recorded.clone() });
            let serve = RcBlock::new(move |raw: RawXpc| {
                // SAFETY: as above.
                let Some(message) = (unsafe { XpcObject::retained(raw) }) else { return };
                let Some(mut reply) = XpcDictionary::reply_to(&message) else { return };
                if message.get("read").is_some() {
                    reply.set("answered", XpcObject::boolean(true));
                    peer.send(&reply.build());
                    return;
                }
                peer.clone().push(1, reply.build(), acknowledgement_key);
            });
            // SAFETY: a new peer connection, suspended until resumed; XPC copies the block.
            unsafe {
                xpc_connection_set_event_handler(connection.raw(), &serve);
                xpc_connection_resume(connection.raw());
            }
        });
        // SAFETY: the listener is live and suspended; XPC copies the block.
        unsafe {
            xpc_connection_set_event_handler(listener.raw(), &accept);
            xpc_connection_resume(listener.raw());
        }
        Self { listener, endpoint, acknowledgements }
    }

    pub fn connect(&self) -> SuspendedXpcConnection {
        connection_to_endpoint(&self.endpoint)
    }

    pub fn acknowledgements(&self) -> Vec<bool> {
        self.acknowledgements.lock().unwrap().clone()
    }
}

impl Drop for XpcTestListener {
    fn drop(&mut self) {
        // SAFETY: a live listener.
        unsafe { xpc_connection_cancel(self.listener.raw()) }
    }
}
