//! A Network.framework connection, watched only for what its path says.

use std::ffi::{CStr, c_char, c_void};

use block2::{Block, RcBlock};

type Object = *mut c_void;

/// `nw_path_status_satisfied`.
const STATUS_SATISFIED: i32 = 1;
/// `nw_path_unsatisfied_reason_local_network_denied`.
const REASON_LOCAL_NETWORK_DENIED: i32 = 3;

#[link(name = "Network", kind = "framework")]
unsafe extern "C" {
    static _nw_parameters_configure_protocol_disable: *const c_void;
    static _nw_parameters_configure_protocol_default_configuration: *const c_void;

    fn nw_endpoint_create_host(hostname: *const c_char, port: *const c_char) -> Object;
    fn nw_parameters_create_secure_udp(configure_dtls: *const c_void, configure_udp: *const c_void) -> Object;
    fn nw_connection_create(endpoint: Object, parameters: Object) -> Object;
    fn nw_connection_set_queue(connection: Object, queue: Object);
    fn nw_connection_set_path_changed_handler(connection: Object, handler: &Block<dyn Fn(Object)>);
    fn nw_connection_start(connection: Object);
    fn nw_connection_cancel(connection: Object);
    fn nw_path_get_status(path: Object) -> i32;
    fn nw_path_get_unsatisfied_reason(path: Object) -> i32;
    fn nw_release(object: Object);
}

unsafe extern "C" {
    fn dispatch_queue_create(label: *const c_char, attr: *const c_void) -> Object;
    fn dispatch_release(object: Object);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PathState {
    Satisfied,
    LocalNetworkDenied,
    Other,
}

/// A started connection; dropping it cancels and releases it.
pub(crate) struct PathConnection {
    connection: Object,
}

// SAFETY: Network.framework objects may be cancelled and released from any thread.
unsafe impl Send for PathConnection {}

impl PathConnection {
    /// `handler` runs on the connection's own serial queue at every path update.
    pub fn udp(host: &CStr, port: &CStr, queue: &CStr, handler: impl Fn(PathState) + Send + 'static) -> Option<Self> {
        let block = RcBlock::new(move |path: Object| {
            // SAFETY: `path` is the live path object the framework hands to the handler.
            let (status, reason) = unsafe { (nw_path_get_status(path), nw_path_get_unsatisfied_reason(path)) };
            handler(if reason == REASON_LOCAL_NETWORK_DENIED {
                PathState::LocalNetworkDenied
            } else if status == STATUS_SATISFIED {
                PathState::Satisfied
            } else {
                PathState::Other
            });
        });
        // SAFETY: the strings are NUL-terminated; the two configuration blocks are the framework's
        // own constants; every created object is checked for null and released once; the framework
        // copies the handler block and retains the queue and endpoint it keeps.
        unsafe {
            let endpoint = nw_endpoint_create_host(host.as_ptr(), port.as_ptr());
            if endpoint.is_null() {
                return None;
            }
            let parameters = nw_parameters_create_secure_udp(
                _nw_parameters_configure_protocol_disable,
                _nw_parameters_configure_protocol_default_configuration,
            );
            if parameters.is_null() {
                nw_release(endpoint);
                return None;
            }
            let connection = nw_connection_create(endpoint, parameters);
            nw_release(parameters);
            nw_release(endpoint);
            if connection.is_null() {
                return None;
            }
            let queue = dispatch_queue_create(queue.as_ptr(), std::ptr::null());
            nw_connection_set_queue(connection, queue);
            dispatch_release(queue);
            nw_connection_set_path_changed_handler(connection, &block);
            nw_connection_start(connection);
            Some(Self { connection })
        }
    }
}

impl Drop for PathConnection {
    fn drop(&mut self) {
        // SAFETY: the connection was created by `udp` and is released only here.
        unsafe {
            nw_connection_cancel(self.connection);
            nw_release(self.connection);
        }
    }
}
