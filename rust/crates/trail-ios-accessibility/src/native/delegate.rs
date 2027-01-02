//! The translator's bridge delegate: it carries each translator request to the simulator of the
//! request's token and waits for the answer.

use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, c_void};
use std::mem::transmute;
use std::sync::atomic::{AtomicBool, Ordering};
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
use crate::elements::{RequestBudget, TREE_LOG};
use crate::turn::lend;

/// How long one request waits for the guest's answer before it is answered empty.
const RESPONSE_TIMEOUT: Duration = Duration::from_secs(10);

/// How often a request waiting for the guest looks whether its caller gave up.
const CANCEL_CHECK_INTERVAL: Duration = Duration::from_millis(20);

/// A round trip at least this long is logged with its request type: a read that usually answers in
/// a few milliseconds and stalls instead shows which request the guest held.
const SLOW_REQUEST: Duration = Duration::from_millis(500);

/// The request type of a hit-test: the client it is sent as changes how the guest answers a point
/// ([`ClientTypes::hit_tests`]).
const HIT_TEST_REQUEST_TYPE: i64 = 6;

/// Which client the requests of a token say they come from; `None` is the translator's own.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct ClientTypes {
    /// Every request but a hit-test. See [`crate::IosAccessibilityTreeView`].
    pub requests: Option<i64>,
    /// As the translator's own, the guest looks for an accessibility element and goes through what
    /// is not one. As the automation client, it also asks UIKit who takes a touch at the point.
    pub hit_tests: Option<i64>,
}

impl ClientTypes {
    fn of(self, request_type: Option<i64>) -> Option<i64> {
        if request_type == Some(HIT_TEST_REQUEST_TYPE) { self.hit_tests } else { self.requests }
    }
}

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

/// Round trips to the guest for one token so far.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct RequestStatistics {
    pub count: usize,
    /// The time spent waiting for their answers.
    pub waited: Duration,
    /// The time spent, once an answer came, waiting for the translator.
    pub in_line: Duration,
}

impl RequestStatistics {
    pub fn since(self, earlier: Self) -> Self {
        Self {
            count: self.count - earlier.count,
            waited: self.waited.saturating_sub(earlier.waited),
            in_line: self.in_line.saturating_sub(earlier.in_line),
        }
    }
}

#[derive(Clone)]
struct Registration {
    device: PlatformObject,
    client_types: ClientTypes,
    budget: RequestBudget,
    statistics: Arc<Mutex<RequestStatistics>>,
    /// Set when the caller of the work this token serves gave up: a request waiting for the guest
    /// stops waiting and is answered empty, so the read ends and gives its turn back at once.
    cancelled: Arc<AtomicBool>,
}

#[derive(Default)]
pub(crate) struct Ivars {
    registrations: Mutex<HashMap<String, Registration>>,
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
        let this = Self::alloc().set_ivars(Ivars::default());
        // SAFETY: `NSObject`'s initializer.
        unsafe { msg_send![super(this), init] }
    }

    fn registrations(&self) -> MutexGuard<'_, HashMap<String, Registration>> {
        self.ivars().registrations.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `cancelled`: the caller's flag, set when it gives up.
    pub fn register(
        this: &Retained<Self>,
        token: &str,
        device: &PlatformObject,
        client_types: ClientTypes,
        cancelled: &Arc<AtomicBool>,
    ) -> TokenRegistration {
        let registration = Registration {
            device: device.clone(),
            client_types,
            cancelled: cancelled.clone(),
            budget: RequestBudget::new(trail_base::ContinuousRuntimeClock::shared()),
            statistics: Arc::default(),
        };
        this.registrations().insert(token.to_owned(), registration);
        TokenRegistration { delegate: this.clone(), token: token.to_owned() }
    }

    pub fn request_budget(&self, token: &str) -> Option<RequestBudget> {
        self.registrations().get(token).map(|registration| registration.budget.clone())
    }

    pub fn statistics(&self, token: &str) -> RequestStatistics {
        self.registrations().get(token).map_or_else(RequestStatistics::default, |registration| {
            *registration.statistics.lock().unwrap_or_else(PoisonError::into_inner)
        })
    }

    fn response_block(&self, token: &str) -> Option<Retained<AnyObject>> {
        // Released before the block runs: a request never holds a lock of the delegate.
        let registration = self.registrations().get(token).cloned();
        let block: RcBlock<dyn Fn(*mut AnyObject) -> *mut AnyObject> =
            RcBlock::with_encoding::<_, _, _, ObjectToObjectBlock<AnyObject, AnyObject>>(
                move |request: *mut AnyObject| -> *mut AnyObject {
                    // SAFETY: the translator passes a live request, or nil.
                    let request = unsafe { keep(request) };
                    let response = match (&registration, request) {
                        (Some(registration), Some(request)) => send(registration, &request),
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

/// Sends one request to the simulator and waits for its answer, with the translator lent to the
/// reads of other devices meanwhile.
fn send(registration: &Registration, request: &NSObject) -> Option<Retained<AnyObject>> {
    if registration.cancelled.load(Ordering::Relaxed) || registration.budget.remaining(RESPONSE_TIMEOUT).is_zero() {
        return None;
    }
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
    let request_type = request_type(request);
    if let Some(client_type) = registration.client_types.of(request_type) {
        apply_client_type(client_type, request_type, request);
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
    let (answer, waited) = lend(|| {
        let answer = wait_for_answer(&receiver, RESPONSE_TIMEOUT, &registration.budget, &registration.cancelled);
        (answer, started.elapsed())
    });
    let in_line = started.elapsed().saturating_sub(waited);
    registration.budget.extend(in_line);
    if waited >= SLOW_REQUEST {
        TREE_LOG.debug(
            "Slow accessibility request",
            &[
                ("requestType", LogValue::public(request_type.unwrap_or(-1))),
                ("ms", LogValue::public(waited.as_millis() as u64)),
                ("answered", LogValue::public(answer.is_some())),
                ("cancelled", LogValue::public(registration.cancelled.load(Ordering::Relaxed))),
            ],
        );
    }
    let mut statistics = registration.statistics.lock().unwrap_or_else(PoisonError::into_inner);
    statistics.count += 1;
    statistics.waited += waited;
    statistics.in_line += in_line;
    answer.map(|answer| answer.0)
}

/// The guest's answer, bounded by both the single request timeout and the token's deadline.
fn wait_for_answer<T>(
    receiver: &mpsc::Receiver<Option<T>>,
    timeout: Duration,
    budget: &RequestBudget,
    cancelled: &AtomicBool,
) -> Option<T> {
    let deadline = Instant::now() + timeout;
    loop {
        let left = budget.remaining(deadline.saturating_duration_since(Instant::now()));
        if left.is_zero() || cancelled.load(Ordering::Relaxed) {
            return None;
        }
        match receiver.recv_timeout(left.min(CANCEL_CHECK_INTERVAL)) {
            Ok(answer) => return answer,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => return None,
        }
    }
}

/// The request's `requestType`, when it has one.
fn request_type(request: &NSObject) -> Option<i64> {
    let object = PlatformObject::new(request.retain());
    if !object.responds_to(sel!(requestType)) {
        return None;
    }
    // A request type is a small number; `unsigned` reads it as it is.
    object.unsigned("requestType").and_then(|value| i64::try_from(value).ok())
}

fn apply_client_type(client_type: i64, request_type: Option<i64>, request: &NSObject) {
    static SEEN_REQUEST_TYPES: LazyLock<Mutex<HashSet<i64>>> = LazyLock::new(Mutex::default);
    let object = PlatformObject::new(request.retain());
    if !object.responds_to(sel!(setClientType:)) || request_type.is_none() {
        return;
    }
    if let Some(request_type) = request_type
        && SEEN_REQUEST_TYPES.lock().unwrap_or_else(PoisonError::into_inner).insert(request_type)
    {
        // The hit-test rule rests on its request type being 6 (AXe v2.0.4 found it so); a runtime
        // that numbers it otherwise shows here first. Assistive reads set no client type, so they
        // do not show here.
        TREE_LOG.debug(
            "AX request type seen",
            &[("requestType", LogValue::public(request_type)), ("hitTest", LogValue::public(HIT_TEST_REQUEST_TYPE))],
        );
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_hit_test_is_sent_as_its_own_client() {
        let types = ClientTypes { requests: Some(2), hit_tests: None };
        assert_eq!(
            [types.of(Some(HIT_TEST_REQUEST_TYPE)), types.of(Some(1)), types.of(None)],
            [None, Some(2), Some(2)]
        );
        let touch = ClientTypes { requests: Some(2), hit_tests: Some(2) };
        assert_eq!(touch.of(Some(HIT_TEST_REQUEST_TYPE)), Some(2));
    }

    #[test]
    fn system_sheet_requests_use_the_time_left_on_the_token() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/86
        let clock = Arc::new(trail_base::testing::FakeRuntimeClock::new(9));
        let budget = RequestBudget::new(clock.clone());
        let callback = budget.clone();
        let guard = budget.limit(Duration::from_millis(100));
        clock.advance_by(80_000_000);
        assert_eq!(callback.remaining(RESPONSE_TIMEOUT), Duration::from_millis(20));
        clock.advance_by(20_000_000);
        assert_eq!(callback.remaining(RESPONSE_TIMEOUT), Duration::ZERO);
        let (sender, receiver) = mpsc::sync_channel(1);
        let cancelled = AtomicBool::new(false);
        sender.send(Some(7)).unwrap();
        assert_eq!(wait_for_answer(&receiver, RESPONSE_TIMEOUT, &callback, &cancelled), None);
        drop(guard);
        assert_eq!(wait_for_answer(&receiver, RESPONSE_TIMEOUT, &callback, &cancelled), Some(7));
    }

    #[test]
    fn the_time_in_line_for_the_translator_is_not_taken_from_the_guest() {
        let clock = Arc::new(trail_base::testing::FakeRuntimeClock::new(9));
        let budget = RequestBudget::new(clock.clone());
        budget.extend(Duration::from_millis(30));
        assert_eq!(budget.remaining(RESPONSE_TIMEOUT), RESPONSE_TIMEOUT);
        let _guard = budget.limit(Duration::from_millis(100));
        clock.advance_by(80_000_000);
        budget.extend(Duration::from_millis(30));
        assert_eq!(budget.remaining(RESPONSE_TIMEOUT), Duration::from_millis(50));
    }

    #[test]
    fn a_request_whose_caller_gave_up_stops_waiting_for_the_guest() {
        let (_sender, receiver) = mpsc::sync_channel::<Option<u8>>(1);
        let budget = RequestBudget::new(trail_base::ContinuousRuntimeClock::shared());
        let cancelled = AtomicBool::new(true);
        let started = Instant::now();
        assert_eq!(wait_for_answer(&receiver, RESPONSE_TIMEOUT, &budget, &cancelled), None);
        // One check interval at most, never the ten seconds of the timeout.
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn an_answer_that_arrives_is_returned_and_a_missing_one_ends_at_the_timeout() {
        let (sender, receiver) = mpsc::sync_channel::<Option<u8>>(1);
        let budget = RequestBudget::new(trail_base::ContinuousRuntimeClock::shared());
        let cancelled = AtomicBool::new(false);
        sender.send(Some(7)).unwrap();
        assert_eq!(wait_for_answer(&receiver, RESPONSE_TIMEOUT, &budget, &cancelled), Some(7));
        assert_eq!(wait_for_answer(&receiver, Duration::from_millis(30), &budget, &cancelled), None);
    }
}
