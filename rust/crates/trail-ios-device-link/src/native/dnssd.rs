//! DNS service discovery through mDNSResponder: browsing a service type, following the TXT record
//! of each instance and resolving an instance to its host. Callbacks only run inside
//! `DNSServiceProcessResult`, on the thread that calls it, and only record what arrived.

use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char, c_void};
use std::os::fd::RawFd;
use std::ptr;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

type ServiceRef = *mut c_void;

const FLAG_ADD: u32 = 0x2;
const FLAG_SHARE_CONNECTION: u32 = 0x4000;
const TYPE_TXT: u16 = 16;
const CLASS_IN: u16 = 1;
const MAX_DOMAIN_NAME: usize = 1009;
const NO_ERROR: i32 = 0;
/// `kDNSServiceErr_BadParam`, for a name that cannot be passed to the daemon.
const BAD_PARAMETER: i32 = -65540;
/// `kDNSServiceErr_Unknown`.
const UNKNOWN: i32 = -65537;
/// `kDNSServiceErr_PolicyDenied`: what the system answers a process without the Local Network
/// permission.
pub(crate) const POLICY_DENIED: i32 = -65570;
/// `kDNSServiceErr_ServiceNotRunning`: mDNSResponder went away; every ref is dead.
pub(crate) const SERVICE_NOT_RUNNING: i32 = -65563;

type BrowseReply =
    unsafe extern "C" fn(ServiceRef, u32, u32, i32, *const c_char, *const c_char, *const c_char, *mut c_void);
type ResolveReply =
    unsafe extern "C" fn(ServiceRef, u32, u32, i32, *const c_char, *const c_char, u16, u16, *const u8, *mut c_void);
type QueryReply =
    unsafe extern "C" fn(ServiceRef, u32, u32, i32, *const c_char, u16, u16, u16, *const c_void, u32, *mut c_void);

unsafe extern "C" {
    fn DNSServiceCreateConnection(sd_ref: *mut ServiceRef) -> i32;
    fn DNSServiceBrowse(
        sd_ref: *mut ServiceRef,
        flags: u32,
        interface_index: u32,
        regtype: *const c_char,
        domain: *const c_char,
        callback: BrowseReply,
        context: *mut c_void,
    ) -> i32;
    fn DNSServiceResolve(
        sd_ref: *mut ServiceRef,
        flags: u32,
        interface_index: u32,
        name: *const c_char,
        regtype: *const c_char,
        domain: *const c_char,
        callback: ResolveReply,
        context: *mut c_void,
    ) -> i32;
    fn DNSServiceQueryRecord(
        sd_ref: *mut ServiceRef,
        flags: u32,
        interface_index: u32,
        fullname: *const c_char,
        rrtype: u16,
        rrclass: u16,
        callback: QueryReply,
        context: *mut c_void,
    ) -> i32;
    fn DNSServiceConstructFullName(
        fullname: *mut c_char,
        service: *const c_char,
        regtype: *const c_char,
        domain: *const c_char,
    ) -> i32;
    fn DNSServiceRefSockFD(sd_ref: ServiceRef) -> i32;
    fn DNSServiceProcessResult(sd_ref: ServiceRef) -> i32;
    fn DNSServiceRefDeallocate(sd_ref: ServiceRef);
}

/// One service instance.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct ServiceKey {
    pub name: String,
    pub regtype: String,
    pub domain: String,
}

/// What arrived since the last `process`.
#[derive(Debug)]
pub(crate) enum Found {
    /// An instance appeared on (or left) one interface.
    Service {
        key: ServiceKey,
        interface: u32,
        added: bool,
    },
    /// The TXT record of an instance.
    Txt {
        key: ServiceKey,
        record: Vec<u8>,
    },
    Error(i32),
}

type Inbox = Arc<Mutex<Vec<Found>>>;

fn push(inbox: &Inbox, found: Found) {
    inbox.lock().unwrap_or_else(PoisonError::into_inner).push(found);
}

struct QueryContext {
    key: ServiceKey,
    inbox: Inbox,
}

struct Query {
    sd_ref: ServiceRef,
    /// Read by the callbacks of `sd_ref`; lives as long as it does.
    _context: Box<QueryContext>,
}

/// # Safety
/// `text` is null or a NUL-terminated string that lives for the call.
unsafe fn owned(text: *const c_char) -> String {
    if text.is_null() {
        return String::new();
    }
    // SAFETY: the caller's contract.
    unsafe { CStr::from_ptr(text) }.to_string_lossy().into_owned()
}

unsafe extern "C" fn browse_reply(
    _: ServiceRef,
    flags: u32,
    interface: u32,
    error: i32,
    name: *const c_char,
    regtype: *const c_char,
    domain: *const c_char,
    context: *mut c_void,
) {
    // SAFETY: the context is the browser's boxed inbox, alive while the browse ref is.
    let inbox = unsafe { &*context.cast::<Inbox>() };
    if error != NO_ERROR {
        push(inbox, Found::Error(error));
        return;
    }
    // SAFETY: the daemon passes NUL-terminated strings valid for the callback.
    let key = unsafe { ServiceKey { name: owned(name), regtype: owned(regtype), domain: owned(domain) } };
    push(inbox, Found::Service { key, interface, added: flags & FLAG_ADD != 0 });
}

unsafe extern "C" fn query_reply(
    _: ServiceRef,
    flags: u32,
    _: u32,
    error: i32,
    _: *const c_char,
    _: u16,
    _: u16,
    length: u16,
    data: *const c_void,
    _: u32,
    context: *mut c_void,
) {
    // SAFETY: the context is this query's box, alive while its ref is.
    let context = unsafe { &*context.cast::<QueryContext>() };
    if error != NO_ERROR {
        push(&context.inbox, Found::Error(error));
        return;
    }
    // A removed record is followed by the one that replaces it.
    if flags & FLAG_ADD == 0 || data.is_null() {
        return;
    }
    // SAFETY: the daemon passes `length` bytes of record data valid for the callback.
    let record = unsafe { std::slice::from_raw_parts(data.cast::<u8>(), usize::from(length)) }.to_vec();
    push(&context.inbox, Found::Txt { key: context.key.clone(), record });
}

/// What waiting for the daemon ended with.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Wait {
    Ready,
    /// The stop descriptor became readable or closed.
    Stopped,
    TimedOut,
    Failed,
}

fn poll_two(first: RawFd, second: Option<RawFd>, timeout: Option<Duration>) -> Wait {
    let entry = |fd| libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
    // A negative descriptor is ignored by `poll`.
    let mut fds = [entry(first), entry(second.unwrap_or(-1))];
    let milliseconds = timeout.map_or(-1, |timeout| i32::try_from(timeout.as_millis()).unwrap_or(i32::MAX));
    loop {
        // SAFETY: `fds` is an array of two initialized entries.
        let ready = unsafe { libc::poll(fds.as_mut_ptr(), 2, milliseconds) };
        if ready == 0 {
            return Wait::TimedOut;
        }
        if ready > 0 {
            return if fds[1].revents != 0 { Wait::Stopped } else { Wait::Ready };
        }
        if std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            return Wait::Failed;
        }
    }
}

/// A browse of one service type, with the TXT queries of its instances on one shared connection.
/// Not `Send`: it is used and dropped on the thread that started it.
pub(crate) struct ServiceBrowser {
    connection: ServiceRef,
    /// Read by the browse callback; lives as long as the connection.
    inbox: Box<Inbox>,
    queries: HashMap<ServiceKey, Query>,
}

impl ServiceBrowser {
    pub fn start(regtype: &CStr) -> Result<Self, i32> {
        let mut connection = ptr::null_mut();
        // SAFETY: `connection` receives the new ref.
        let error = unsafe { DNSServiceCreateConnection(&mut connection) };
        if error != NO_ERROR {
            return Err(error);
        }
        let inbox: Box<Inbox> = Box::default();
        // Owns the connection from here on, so an early return deallocates it.
        let browser = Self { connection, inbox, queries: HashMap::new() };
        let mut browse = browser.connection;
        let context: *const Inbox = &*browser.inbox;
        // SAFETY: a shared-connection operation starts from a copy of the connection ref; the
        // context box outlives the connection.
        let error = unsafe {
            DNSServiceBrowse(
                &mut browse,
                FLAG_SHARE_CONNECTION,
                0,
                regtype.as_ptr(),
                ptr::null(),
                browse_reply,
                context.cast_mut().cast(),
            )
        };
        if error != NO_ERROR {
            return Err(error);
        }
        Ok(browser)
    }

    /// Blocks until the daemon has something, `stop` is readable or closed, or `timeout` passes.
    pub fn wait(&self, stop: RawFd, timeout: Option<Duration>) -> Wait {
        // SAFETY: the connection is alive.
        let fd = unsafe { DNSServiceRefSockFD(self.connection) };
        if fd < 0 {
            return Wait::Failed;
        }
        poll_two(fd, Some(stop), timeout)
    }

    /// Reads one batch of answers; call after `wait` said `Ready`.
    pub fn process(&mut self) -> Result<Vec<Found>, i32> {
        // SAFETY: the connection and every context its callbacks read are alive.
        let error = unsafe { DNSServiceProcessResult(self.connection) };
        if error != NO_ERROR {
            return Err(error);
        }
        Ok(std::mem::take(&mut *self.inbox.lock().unwrap_or_else(PoisonError::into_inner)))
    }

    /// Follows the TXT record of `key` until `forget`.
    pub fn query_txt(&mut self, key: &ServiceKey) -> Result<(), i32> {
        if self.queries.contains_key(key) {
            return Ok(());
        }
        let text = |value: &str| CString::new(value).map_err(|_| BAD_PARAMETER);
        let (name, regtype, domain) = (text(&key.name)?, text(&key.regtype)?, text(&key.domain)?);
        let mut fullname = [0 as c_char; MAX_DOMAIN_NAME];
        // SAFETY: the buffer has the size the function documents and the strings are
        // NUL-terminated.
        let error = unsafe {
            DNSServiceConstructFullName(fullname.as_mut_ptr(), name.as_ptr(), regtype.as_ptr(), domain.as_ptr())
        };
        if error != NO_ERROR {
            return Err(error);
        }
        let context = Box::new(QueryContext { key: key.clone(), inbox: (*self.inbox).clone() });
        let mut sd_ref = self.connection;
        let pointer: *const QueryContext = &*context;
        // SAFETY: a shared-connection operation starts from a copy of the connection ref; the
        // context box is kept with the ref.
        let error = unsafe {
            DNSServiceQueryRecord(
                &mut sd_ref,
                FLAG_SHARE_CONNECTION,
                0,
                fullname.as_ptr(),
                TYPE_TXT,
                CLASS_IN,
                query_reply,
                pointer.cast_mut().cast(),
            )
        };
        if error != NO_ERROR {
            return Err(error);
        }
        self.queries.insert(key.clone(), Query { sd_ref, _context: context });
        Ok(())
    }

    pub fn forget(&mut self, key: &ServiceKey) {
        if let Some(query) = self.queries.remove(key) {
            // SAFETY: a live subordinate ref, deallocated once, outside any callback.
            unsafe { DNSServiceRefDeallocate(query.sd_ref) };
        }
    }
}

impl Drop for ServiceBrowser {
    fn drop(&mut self) {
        // SAFETY: deallocating the shared connection ends every operation on it; the subordinate
        // refs are not deallocated again, and the contexts are freed after this.
        unsafe { DNSServiceRefDeallocate(self.connection) };
    }
}

unsafe extern "C" fn resolve_reply(
    _: ServiceRef,
    _: u32,
    _: u32,
    error: i32,
    _: *const c_char,
    host: *const c_char,
    _: u16,
    _: u16,
    _: *const u8,
    context: *mut c_void,
) {
    if error != NO_ERROR || host.is_null() {
        return;
    }
    // SAFETY: the context is the caller's `Option<String>`, alive during `resolve_host`, and `host`
    // is a NUL-terminated string valid for the callback.
    unsafe { *context.cast::<Option<String>>() = Some(owned(host)) };
}

/// The host name of a service instance, `None` when it does not answer within `timeout`. Blocks.
pub(crate) fn resolve_host(key: &ServiceKey, timeout: Duration) -> Result<Option<String>, i32> {
    let text = |value: &str| CString::new(value).map_err(|_| BAD_PARAMETER);
    let (name, regtype, domain) = (text(&key.name)?, text(&key.regtype)?, text(&key.domain)?);
    let mut host: Option<String> = None;
    let mut sd_ref = ptr::null_mut();
    // SAFETY: the strings are NUL-terminated and `host` outlives the ref, deallocated below.
    let error = unsafe {
        DNSServiceResolve(
            &mut sd_ref,
            0,
            0,
            name.as_ptr(),
            regtype.as_ptr(),
            domain.as_ptr(),
            resolve_reply,
            (&raw mut host).cast(),
        )
    };
    if error != NO_ERROR {
        return Err(error);
    }
    // SAFETY: `sd_ref` is the live ref just created.
    let fd = unsafe { DNSServiceRefSockFD(sd_ref) };
    let result = match poll_two(fd, None, Some(timeout)) {
        // SAFETY: as above.
        Wait::Ready => match unsafe { DNSServiceProcessResult(sd_ref) } {
            NO_ERROR => Ok(()),
            error => Err(error),
        },
        Wait::TimedOut => Ok(()),
        Wait::Stopped | Wait::Failed => Err(UNKNOWN),
    };
    // SAFETY: deallocated once; no callback runs afterwards.
    unsafe { DNSServiceRefDeallocate(sd_ref) };
    result.map(|()| host)
}
