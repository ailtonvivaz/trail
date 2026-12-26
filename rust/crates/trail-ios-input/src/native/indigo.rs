//! The IOHID and SimulatorKit entry points that build Indigo HID messages, and
//! `SimDeviceLegacyHIDClient`, which delivers them. The IOHID parent/finger and SimulatorKit wrapper
//! recipe is derived from Baguette 0.1.77 (Apache-2.0).

use std::ffi::{CStr, c_void};
use std::ptr::NonNull;
use std::sync::Mutex;
use std::sync::PoisonError;

use block2::{Block, RcBlock};
use objc2::rc::{Allocated, Retained};
use objc2::runtime::{AnyClass, AnyObject, Bool, Sel};
use objc2::{msg_send, sel};
use objc2_foundation::NSError;
use tokio::sync::oneshot;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::{DynamicLibrary, EmptyBlock, PlatformObject, platform_class, pooled};

use crate::indigo_message::patch_indigo_message;
use crate::input_plan::IosSimulatorInputPlan;

type CreateDigitizerFn = unsafe extern "C" fn(
    *const c_void,
    u64,
    u32,
    u32,
    u32,
    u32,
    u32,
    f64,
    f64,
    f64,
    f64,
    f64,
    bool,
    bool,
    u32,
) -> *mut c_void;
type CreateFingerFn =
    unsafe extern "C" fn(*const c_void, u64, u32, u32, u32, f64, f64, f64, f64, f64, bool, bool, u32) -> *mut c_void;
type AppendEventFn = unsafe extern "C" fn(*mut c_void, *mut c_void, u32);
type TrackpadWrapFn = unsafe extern "C" fn(*const c_void) -> *mut c_void;
/// `CGPoint` as Apple's functions read it.
#[repr(C)]
struct Point {
    x: f64,
    y: f64,
}
type MouseEventFn = unsafe extern "C" fn(*const Point, *const Point, u32, i32, f64, f64, u32) -> *mut c_void;
type ButtonFn = unsafe extern "C" fn(u32, u32, u32) -> *mut c_void;
type HidArbitraryFn = unsafe extern "C" fn(u32, u32, u32, u32) -> *mut c_void;
type ServiceFn = unsafe extern "C" fn() -> *mut c_void;
type SendFn = unsafe extern "C" fn(*const AnyObject, Sel, *mut c_void, Bool, *const c_void, &Block<dyn Fn()>);

unsafe extern "C" {
    fn CFRelease(object: *const c_void);
    fn dispatch_queue_create(label: *const std::ffi::c_char, attributes: *const c_void) -> *mut c_void;
    fn dispatch_release(object: *mut c_void);
    fn malloc_size(pointer: *const c_void) -> usize;
}

/// One Indigo message SimulatorKit allocated. Freed unless the HID client takes it.
pub(crate) struct IndigoMessage(NonNull<c_void>);

// SAFETY: a heap buffer with one owner.
unsafe impl Send for IndigoMessage {}

impl Drop for IndigoMessage {
    fn drop(&mut self) {
        // SAFETY: the message was allocated with `malloc` and was not handed over.
        unsafe { libc::free(self.0.as_ptr()) }
    }
}

impl IndigoMessage {
    fn new(raw: *mut c_void) -> Option<Self> {
        NonNull::new(raw).map(Self)
    }

    fn bytes(&mut self) -> &mut [u8] {
        // SAFETY: `malloc_size` is the usable size of this live allocation, which this value owns.
        unsafe {
            let length = malloc_size(self.0.as_ptr());
            std::slice::from_raw_parts_mut(self.0.as_ptr().cast(), length)
        }
    }

    fn release_to_callee(self) -> *mut c_void {
        std::mem::ManuallyDrop::new(self).0.as_ptr()
    }
}

/// The HID functions of the loaded frameworks.
#[derive(Clone, Copy)]
pub(crate) struct IndigoSymbols {
    create_digitizer: CreateDigitizerFn,
    create_finger: CreateFingerFn,
    append_event: AppendEventFn,
    wrap_trackpad: TrackpadWrapFn,
    make_mouse_event: MouseEventFn,
    make_button: ButtonFn,
    make_hid: HidArbitraryFn,
    create_pointer_service: Option<ServiceFn>,
    create_mouse_service: Option<ServiceFn>,
    remove_pointer_service: Option<ServiceFn>,
}

/// One digitizer contact as `IndigoSymbols::digitizer` builds it.
#[derive(Debug, Clone, Copy)]
pub(crate) struct IndigoContact {
    pub x: f64,
    pub y: f64,
    pub identifier: u32,
    pub event_mask: u32,
    pub touching: bool,
    pub target: u32,
}

impl IndigoSymbols {
    pub(crate) fn resolve(simulator_kit: DynamicLibrary) -> Option<Self> {
        let global = |name: &CStr| {
            // SAFETY: a valid C string looked up in the images already loaded.
            NonNull::new(unsafe { libc::dlsym(libc::RTLD_DEFAULT, name.as_ptr()) })
        };
        let kit = |name: &CStr| simulator_kit.symbol(name);
        // SAFETY (all transmutes): each symbol is the function of that name, whose signature is the
        // type it becomes.
        macro_rules! function {
            ($symbol:expr, $type:ty) => {
                unsafe { std::mem::transmute::<*mut c_void, $type>($symbol.as_ptr()) }
            };
        }
        Some(Self {
            create_digitizer: function!(global(c"IOHIDEventCreateDigitizerEvent")?, CreateDigitizerFn),
            create_finger: function!(global(c"IOHIDEventCreateDigitizerFingerEvent")?, CreateFingerFn),
            append_event: function!(global(c"IOHIDEventAppendEvent")?, AppendEventFn),
            wrap_trackpad: function!(kit(c"IndigoHIDMessageForTrackpadEventFromHIDEventRef")?, TrackpadWrapFn),
            make_mouse_event: function!(kit(c"IndigoHIDMessageForMouseNSEvent")?, MouseEventFn),
            make_button: function!(kit(c"IndigoHIDMessageForButton")?, ButtonFn),
            make_hid: function!(kit(c"IndigoHIDMessageForHIDArbitrary")?, HidArbitraryFn),
            create_pointer_service: kit(c"IndigoHIDMessageToCreatePointerService")
                .map(|symbol| function!(symbol, ServiceFn)),
            create_mouse_service: kit(c"IndigoHIDMessageToCreateMouseService")
                .map(|symbol| function!(symbol, ServiceFn)),
            remove_pointer_service: kit(c"IndigoHIDMessageToRemovePointerService")
                .map(|symbol| function!(symbol, ServiceFn)),
        })
    }

    /// A touch on the panel `contact.target`: a digitizer parent with one finger, wrapped as a
    /// trackpad message and retargeted.
    pub(crate) fn digitizer(&self, timestamp: u64, contact: IndigoContact) -> TrailResult<IndigoMessage> {
        let IndigoContact { x, y, identifier, event_mask, touching, target } = contact;
        // SAFETY: the arguments match the functions' signatures; each create returns +1, released
        // below. The wrapper only reads the event.
        unsafe {
            let parent = (self.create_digitizer)(
                std::ptr::null(),
                timestamp,
                2,
                0,
                identifier,
                event_mask,
                0,
                x,
                y,
                0.0,
                0.0,
                0.0,
                touching,
                touching,
                0,
            );
            if parent.is_null() {
                return Err(IosSimulatorInputPlan::unsupported("IOHID could not build a digitizer event."));
            }
            let finger = (self.create_finger)(
                std::ptr::null(),
                timestamp,
                0,
                identifier,
                event_mask,
                x,
                y,
                0.0,
                0.0,
                0.0,
                touching,
                touching,
                0,
            );
            if finger.is_null() {
                CFRelease(parent);
                return Err(IosSimulatorInputPlan::unsupported("IOHID could not build a finger event."));
            }
            (self.append_event)(parent, finger, 0);
            let message = IndigoMessage::new((self.wrap_trackpad)(parent));
            CFRelease(finger);
            CFRelease(parent);
            let mut message = message
                .ok_or_else(|| IosSimulatorInputPlan::unsupported("SimulatorKit rejected the digitizer event."))?;
            patch_indigo_message(message.bytes(), target);
            Ok(message)
        }
    }

    pub(crate) fn mouse_event(&self, x: f64, y: f64, event_type: i32, edge: u32) -> Option<IndigoMessage> {
        let point = Point { x, y };
        // SAFETY: the function reads the point during the call; the second point is optional.
        IndigoMessage::new(unsafe {
            (self.make_mouse_event)(&point, std::ptr::null(), 0x32, event_type, 1.0, 1.0, edge)
        })
    }

    pub(crate) fn button(&self, source: u32, operation: u32, target: u32) -> Option<IndigoMessage> {
        // SAFETY: three integers, as the signature says.
        IndigoMessage::new(unsafe { (self.make_button)(source, operation, target) })
    }

    pub(crate) fn key(&self, target: u32, page: u32, usage: u32, operation: u32) -> Option<IndigoMessage> {
        // SAFETY: four integers, as the signature says.
        IndigoMessage::new(unsafe { (self.make_hid)(target, page, usage, operation) })
    }

    fn service(function: Option<ServiceFn>) -> Option<IndigoMessage> {
        // SAFETY: the function takes nothing and returns a message or null.
        IndigoMessage::new(unsafe { function?() })
    }

    pub(crate) fn create_pointer_service(&self) -> Option<IndigoMessage> {
        Self::service(self.create_pointer_service)
    }

    pub(crate) fn create_mouse_service(&self) -> Option<IndigoMessage> {
        Self::service(self.create_mouse_service)
    }

    pub(crate) fn remove_pointer_service(&self) -> Option<IndigoMessage> {
        Self::service(self.remove_pointer_service)
    }
}

struct CompletionQueue(*mut c_void);

impl Drop for CompletionQueue {
    fn drop(&mut self) {
        // SAFETY: the wrapper owns the reference `dispatch_queue_create` returned.
        unsafe { dispatch_release(self.0) }
    }
}

/// `SimDeviceLegacyHIDClient` for one booted device.
pub(crate) struct IndigoClient {
    client: Retained<AnyObject>,
    queue: CompletionQueue,
}

// SAFETY: SimulatorKit's client takes messages from any thread (its tools call it from their own
// queues), and dispatch queues are thread safe.
unsafe impl Send for IndigoClient {}
// SAFETY: as above.
unsafe impl Sync for IndigoClient {}

impl IndigoClient {
    /// Blocks on the CoreSimulator service.
    pub(crate) fn new(device: &PlatformObject, queue_label: &str) -> TrailResult<Self> {
        let unsupported = |message: &str| IosSimulatorInputPlan::unsupported(message);
        pooled(|| {
            let class: &AnyClass = platform_class(c"_TtC12SimulatorKit24SimDeviceLegacyHIDClient")
                .ok_or_else(|| unsupported("SimulatorKit HID client is unavailable."))?;
            if class.instance_method(sel!(initWithDevice:error:)).is_none() {
                return Err(unsupported("SimulatorKit HID client initializer is unavailable."));
            }
            // SAFETY: `alloc` on a class that has the initializer, checked above.
            let allocated: Allocated<AnyObject> = unsafe { msg_send![class, alloc] };
            // SAFETY: the initializer takes a device and an error out-pointer and returns the object
            // or nil.
            let client: Result<Retained<AnyObject>, Retained<NSError>> =
                unsafe { msg_send![allocated, initWithDevice: device.as_object(), error: _] };
            let client = client.map_err(|_| {
                TrailError::new(
                    TrailErrorCode::InputUnsupported,
                    "SimulatorKit could not initialize HID for this device.",
                )
            })?;
            let label = std::ffi::CString::new(queue_label).unwrap_or_default();
            // SAFETY: a C string label and no attributes make a serial queue.
            let queue = CompletionQueue(unsafe { dispatch_queue_create(label.as_ptr(), std::ptr::null()) });
            Ok(Self { client, queue })
        })
    }

    /// Hands `message` to the client, which frees it, and waits until it says it was sent.
    pub(crate) async fn send(&self, message: IndigoMessage) -> TrailResult<()> {
        let (sender, receiver) = oneshot::channel::<()>();
        pooled(|| {
            let selector = sel!(sendWithMessage:freeWhenDone:completionQueue:completion:);
            let method = self
                .client
                .class()
                .instance_method(selector)
                .ok_or_else(|| IosSimulatorInputPlan::unsupported("SimulatorKit HID dispatch is unavailable."))?;
            // SAFETY: the implementation of this selector takes these arguments.
            let send: SendFn = unsafe { std::mem::transmute(method.implementation()) };
            let sender = Mutex::new(Some(sender));
            let completion = RcBlock::with_encoding::<_, _, _, EmptyBlock>(move || {
                if let Some(sender) = sender.lock().unwrap_or_else(PoisonError::into_inner).take() {
                    // The waiter may have gone away.
                    let _ = sender.send(());
                }
            });
            // SAFETY: a live client and queue; the message is the client's from here (free when
            // done) and the block is copied by the callee.
            unsafe {
                send(
                    Retained::as_ptr(&self.client),
                    selector,
                    message.release_to_callee(),
                    Bool::YES,
                    self.queue.0,
                    &completion,
                );
            }
            Ok::<_, TrailError>(())
        })?;
        if receiver.await.is_err() {
            trail_ios_toolchain::LOG.debug("The HID send completion was dropped without running", &[]);
        }
        Ok(())
    }
}
