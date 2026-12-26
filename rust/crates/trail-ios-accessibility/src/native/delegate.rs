//! The translator's bridge delegate: it carries each translator request to the simulator of the
//! request's token and waits for the answer.

use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, c_void};
use std::mem::transmute;
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError, mpsc};
use std::time::{Duration, Instant};

use block2::{Block, RcBlock};
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Sel};
use objc2::{AllocAnyThread as _, DefinedClass as _, Message as _, define_class, msg_send, sel};
use objc2_foundation::{NSNumber, NSObject, NSRect, NSString};
use trail_ios_toolchain::native::{ObjectBlock, ObjectToObjectBlock, PlatformObject, platform_class};
use trail_logging::LogValue;

use super::runtime::{class_implementation, implementation, keep};
use crate::elements::TREE_LOG;

/// How long one request waits for the guest's answer before it is answered empty.
const RESPONSE_TIMEOUT: Duration = Duration::from_secs(10);

/// A hit-test request (`requestType` 6) keeps the translator's client type: another one changes
/// how the guest answers a point.
const HIT_TEST_REQUEST_TYPE: i64 = 6;

unsafe extern "C" {
    fn dispatch_queue_create(label: *const c_char, attributes: *const c_void) -> *mut c_void;
}

/// A serial dispatch queue, never released.
#[derive(Clone, Copy)]
struct Queue(*mut c_void);

// SAFETY: dispatch queues are thread-safe.
unsafe impl Send for Queue {}
// SAFETY: as above.
unsafe impl Sync for Queue {}

/// The queue CoreSimulator delivers the answers on.
static CALLBACK_QUEUE: LazyLock<Queue> = LazyLock::new(|| {
    // SAFETY: the label is a C string literal and a null attribute makes a serial queue.
    Queue(unsafe { dispatch_queue_create(c"app.vivaz.trail.accessibility.callback".as_ptr(), std::ptr::null()) })
});

/// Round trips to the guest so far, and the time spent waiting for their answers.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct RequestStatistics {
    pub count: usize,
    pub waited: Duration,
}

impl RequestStatistics {
    pub fn since(self, earlier: Self) -> Self {
        Self { count: self.count - earlier.count, waited: self.waited.saturating_sub(earlier.waited) }
    }
}

#[derive(Clone)]
struct Registration {
    device: PlatformObject,
    client_type: Option<i64>,
}

pub(crate) struct Ivars {
    registrations: Mutex<HashMap<String, Registration>>,
    statistics: Arc<Mutex<RequestStatistics>>,
}

/// An answer on its way from the callback queue to the thread that waits for it.
struct Answer(Retained<AnyObject>);

// SAFETY: CoreSimulator creates the response for the completion queue and keeps no use of it; it
// is retained here and read by one thread.
unsafe impl Send for Answer {}

define_class!(
    // SAFETY: `NSObject` has no subclassing requirements and the class implements no `Drop`.
    #[unsafe(super(NSObject))]
    #[name = "TrailAccessibilityTranslationDelegate"]
    #[ivars = Ivars]
    pub(crate) struct TranslationDelegate;

    impl TranslationDelegate {
        /// The block the translator runs for each request of `token`. The signature is the
        /// protocol's: an object returned autoreleased.
        #[unsafe(method_id(accessibilityTranslationDelegateBridgeCallbackWithToken:))]
        fn bridge_callback(&self, token: &NSString) -> Option<Retained<AnyObject>> {
            self.response_block(&token.to_string())
        }

        #[unsafe(method(accessibilityTranslationConvertPlatformFrameToSystem:withToken:))]
        fn convert_platform_frame(&self, rect: NSRect, _token: Option<&NSString>) -> NSRect {
            rect
        }

        #[unsafe(method_id(accessibilityTranslationRootParentWithToken:))]
        fn root_parent(&self, _token: Option<&NSString>) -> Option<Retained<AnyObject>> {
            None
        }
    }
);

/// A token's registration; the token is forgotten when this is dropped.
pub(crate) struct TokenRegistration {
    delegate: Retained<TranslationDelegate>,
    token: String,
}

impl Drop for TokenRegistration {
    fn drop(&mut self) {
        self.delegate.registrations().remove(&self.token);
    }
}

impl TranslationDelegate {
    pub fn create() -> Retained<Self> {
        let this = Self::alloc().set_ivars(Ivars { registrations: Mutex::default(), statistics: Arc::default() });
        // SAFETY: `NSObject`'s initializer.
        unsafe { msg_send![super(this), init] }
    }

    fn registrations(&self) -> MutexGuard<'_, HashMap<String, Registration>> {
        self.ivars().registrations.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `client_type`: what every request of this token but a hit-test is sent as (`None`: the
    /// translator's own). See [`crate::IosAccessibilityTreeView`].
    pub fn register(
        this: &Retained<Self>,
        token: &str,
        device: &PlatformObject,
        client_type: Option<i64>,
    ) -> TokenRegistration {
        this.registrations().insert(token.to_owned(), Registration { device: device.clone(), client_type });
        TokenRegistration { delegate: this.clone(), token: token.to_owned() }
    }

    pub fn statistics(&self) -> RequestStatistics {
        *self.ivars().statistics.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn response_block(&self, token: &str) -> Option<Retained<AnyObject>> {
        // Released before the block runs: a request never holds a lock of the delegate.
        let registration = self.registrations().get(token).cloned();
        let statistics = self.ivars().statistics.clone();
        let block: RcBlock<dyn Fn(*mut AnyObject) -> *mut AnyObject> =
            RcBlock::with_encoding::<_, _, _, ObjectToObjectBlock<AnyObject, AnyObject>>(
                move |request: *mut AnyObject| -> *mut AnyObject {
                    // SAFETY: the translator passes a live request, or nil.
                    let request = unsafe { keep(request) };
                    let response = match (&registration, request) {
                        (Some(registration), Some(request)) => send(registration, &request, &statistics),
                        _ => None,
                    };
                    Retained::autorelease_return(response.unwrap_or_else(empty_response))
                },
            );
        // SAFETY: a heap block is an Objective-C object, and `into_raw` hands over its one
        // reference.
        unsafe { Retained::from_raw(RcBlock::into_raw(block).cast::<AnyObject>()) }
    }
}

/// Sends one request to the simulator and waits for its answer.
fn send(
    registration: &Registration,
    request: &NSObject,
    statistics: &Mutex<RequestStatistics>,
) -> Option<Retained<AnyObject>> {
    let device = registration.device.as_object();
    let selector = sel!(sendAccessibilityRequestAsync:completionQueue:completionHandler:);
    let imp = implementation(device, selector)?;
    let (sender, receiver) = mpsc::sync_channel::<Option<Answer>>(1);
    let completion: RcBlock<dyn Fn(*mut AnyObject)> =
        RcBlock::with_encoding::<_, _, _, ObjectBlock<AnyObject>>(move |value: *mut AnyObject| {
            // SAFETY: the completion receives a live response, or nil.
            let answer = unsafe { Retained::retain(value) }.map(Answer);
            // Nobody listens once the wait timed out, and a second completion finds the slot full:
            // either way the answer is dropped.
            let _ = sender.try_send(answer);
        });
    if let Some(client_type) = registration.client_type {
        apply_client_type(client_type, request);
    }
    let started = Instant::now();
    // SAFETY: the device answers the selector; it takes the request, a dispatch queue and a
    // completion block it copies, and returns nothing.
    unsafe {
        let function: unsafe extern "C" fn(
            *const NSObject,
            Sel,
            *const NSObject,
            *mut c_void,
            &Block<dyn Fn(*mut AnyObject)>,
        ) = transmute(imp);
        function(device, selector, request, CALLBACK_QUEUE.0, &completion);
    }
    let answer = receiver.recv_timeout(RESPONSE_TIMEOUT).ok().flatten();
    let waited = started.elapsed();
    let mut statistics = statistics.lock().unwrap_or_else(PoisonError::into_inner);
    statistics.count += 1;
    statistics.waited += waited;
    answer.map(|answer| answer.0)
}

fn apply_client_type(client_type: i64, request: &NSObject) {
    static SEEN_REQUEST_TYPES: LazyLock<Mutex<HashSet<i64>>> = LazyLock::new(Mutex::default);
    let object = PlatformObject::new(request.retain());
    if !object.responds_to(sel!(setClientType:)) || !object.responds_to(sel!(requestType)) {
        return;
    }
    // A request type is a small number; `unsigned` reads it as it is.
    let request_type = object.unsigned("requestType").and_then(|value| i64::try_from(value).ok());
    if let Some(request_type) = request_type
        && SEEN_REQUEST_TYPES.lock().unwrap_or_else(PoisonError::into_inner).insert(request_type)
    {
        // The hit-test rule rests on its request type being 6 (AXe v2.0.4 found it so); a runtime
        // that numbers it otherwise shows here first.
        TREE_LOG.debug(
            "AX request type seen",
            &[("requestType", LogValue::public(request_type)), ("hitTest", LogValue::public(HIT_TEST_REQUEST_TYPE))],
        );
    }
    if request_type == Some(HIT_TEST_REQUEST_TYPE) {
        return;
    }
    let value = NSNumber::new_i64(client_type);
    let key = NSString::from_str("clientType");
    // SAFETY: the request has the `clientType` setter, checked above, which is what
    // `setValue:forKey:` calls with the unboxed number.
    let _: () = unsafe { msg_send![request, setValue: &*value, forKey: &*key] };
}

/// The answer of a request nothing could answer.
fn empty_response() -> Retained<AnyObject> {
    let response = platform_class(c"AXPTranslatorResponse").and_then(|class| {
        let selector = sel!(emptyResponse);
        let imp = class_implementation(class, selector)?;
        // SAFETY: the class method takes no argument and returns an object, which is kept at once.
        unsafe {
            let function: unsafe extern "C" fn(*const objc2::runtime::AnyClass, Sel) -> *mut AnyObject = transmute(imp);
            Retained::retain(function(class, selector))
        }
    });
    response.unwrap_or_else(|| Retained::into_super(NSObject::new()))
}
