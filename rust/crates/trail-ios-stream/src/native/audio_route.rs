//! The simulator's audio IO descriptor, a ROCK proxy: its messages go through Objective-C
//! forwarding, even when no method implementation is present on its concrete class.

use std::ffi::{CStr, c_void};
use std::sync::{Arc, Mutex, PoisonError};

use block2::RcBlock;
use dispatch2::DispatchQueue;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, AnyProtocol, Bool, Sel};
use objc2::sel;
use objc2_foundation::{NSArray, NSError, NSSet, NSString, NSUUID};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::IosSimulatorToolchainResolver;
use trail_ios_toolchain::native::{
    IntegerAndObjectBlock, IosSimulatorPrivateFrameworks, ObjectBlock, pooled, resolve_simulator_device,
};

use super::message;
use crate::audio_route::{IosSimulatorAudioPort, IosSimulatorAudioState, RouteCompletion, SelectionChanged};

const INPUT_SCOPE: usize = 1;
const OUTPUT_SCOPE: usize = 2;

fn unavailable() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "This simulator does not support audio input routing. Check the active Xcode version.",
    )
}

fn route_selector() -> Sel {
    sel!(routeGuestDeviceScope:toHostDeviceUID:completionQueue:completionHandler:)
}

pub struct CoreSimulatorAudioPort {
    descriptor: Retained<AnyObject>,
    /// The identifiers the two callbacks were registered with.
    observers: Mutex<Option<[Retained<NSUUID>; 2]>>,
    _frameworks: IosSimulatorPrivateFrameworks,
}

// SAFETY: CoreSimulator's proxies are used from any thread by Apple's own tools; the route that
// owns this port additionally sends every message from one serial queue.
unsafe impl Send for CoreSimulatorAudioPort {}
// SAFETY: as above.
unsafe impl Sync for CoreSimulatorAudioPort {}

impl CoreSimulatorAudioPort {
    pub fn open(udid: &str) -> TrailResult<Self> {
        pooled(|| {
            let frameworks =
                IosSimulatorPrivateFrameworks::load_active(false, &IosSimulatorToolchainResolver::default())
                    .map_err(|error| error.trail_error(TrailErrorCode::CapabilityUnavailable))?;
            let device =
                resolve_simulator_device(udid, &frameworks.toolchain, true, TrailErrorCode::CapabilityUnavailable)?;
            let descriptor = resolve_descriptor(device.as_object())?;
            Ok(Self { descriptor, observers: Mutex::default(), _frameworks: frameworks })
        })
    }

    /// Sends one of the guest's scopes to the host device `uid`; `failed` is what a refusal says.
    fn route(
        &self,
        scope: usize,
        failed: &'static str,
        uid: &str,
        queue: &DispatchQueue,
        completion: RouteCompletion,
    ) -> TrailResult<()> {
        pooled(|| {
            let completion = Mutex::new(Some(completion));
            let handler = RcBlock::with_encoding::<_, _, _, ObjectBlock<NSError>>(move |error: *mut NSError| {
                let Some(completion) = completion.lock().unwrap_or_else(PoisonError::into_inner).take() else {
                    return;
                };
                // SAFETY: the service lends the error, or nil, for the call.
                completion(match unsafe { error.as_ref() } {
                    Some(error) => Err(TrailError::new(TrailErrorCode::DeviceNotReady, failed)
                        .retryable(true)
                        .detail("status", error.code().to_string())),
                    None => Ok(()),
                });
            });
            let send = message::message_send().ok_or_else(unavailable)?;
            // SAFETY: the signature was checked against the protocol: an unsigned scope, two
            // objects and a block.
            let send: unsafe extern "C-unwind" fn(
                *const AnyObject,
                Sel,
                usize,
                *const NSString,
                *const DispatchQueue,
                *const c_void,
            ) = unsafe { std::mem::transmute(send) };
            let uid = NSString::from_str(uid);
            // SAFETY: every argument is live; the service copies the block and retains the queue.
            unsafe {
                send(
                    &*self.descriptor,
                    route_selector(),
                    scope,
                    &*uid,
                    queue,
                    RcBlock::as_ptr(&handler).cast_const().cast(),
                );
            }
            Ok(())
        })
    }

    /// The string a getter answers; `None` when it is nil, not a string or not answered.
    fn string(&self, selector: Sel) -> Option<String> {
        let value = object(&self.descriptor, selector)?;
        value.downcast_ref::<NSString>().map(NSString::to_string)
    }
}

fn object(receiver: &AnyObject, selector: Sel) -> Option<Retained<AnyObject>> {
    if !message::responds(receiver, selector) {
        return None;
    }
    message::get(receiver, selector)
}

fn resolve_descriptor(device: &AnyObject) -> TrailResult<Retained<AnyObject>> {
    let io = object(device, sel!(io)).ok_or_else(unavailable)?;
    let refresh = sel!(updateIOPorts);
    if !message::responds(&io, refresh) {
        return Err(unavailable());
    }
    message::send(&io, refresh);
    let container = object(&io, sel!(deviceIOPorts)).ok_or_else(unavailable)?;
    let ports = if let Some(array) = container.downcast_ref::<NSArray>() {
        array.to_vec()
    } else if let Some(set) = container.downcast_ref::<NSSet>() {
        set.allObjects().to_vec()
    } else {
        Vec::new()
    };
    let descriptor = ports
        .iter()
        .filter_map(|port| object(port, sel!(descriptor)))
        .find(|descriptor| message::responds(descriptor, route_selector()))
        .ok_or_else(unavailable)?;
    let contract = AnyProtocol::get(c"SimAudioHostRoutable").ok_or_else(unavailable)?;
    let methods: [(Sel, &CStr); 7] = [
        (route_selector(), c"v48@0:8Q16@24@32@?40"),
        (sel!(registerCallbackWithUUID:selectedDeviceUIDChangedCallback:), c"v32@0:8@16@?24"),
        (sel!(registerCallbackWithUUID:availableDevicesChangedCallback:), c"v32@0:8@16@?24"),
        (sel!(unregisterCallbackWithUUID:), c"v24@0:8@16"),
        (sel!(guestInputHostDeviceUID), c"@16@0:8"),
        (sel!(guestOutputHostDeviceUID), c"@16@0:8"),
        (sel!(effectiveDefaultInputDeviceUID), c"@16@0:8"),
    ];
    for (selector, signature) in methods {
        // SAFETY: the protocol is live; the runtime answers a zeroed record for a method it does
        // not declare.
        let types =
            unsafe { objc2::ffi::protocol_getMethodDescription(contract, selector, Bool::YES, Bool::YES) }.types;
        // SAFETY: a type encoding the runtime returns is NUL-terminated and lives with the protocol.
        let matches = !types.is_null() && unsafe { CStr::from_ptr(types) } == signature;
        if !message::responds(&descriptor, selector) || !matches {
            return Err(unavailable());
        }
    }
    Ok(descriptor)
}

fn register(receiver: &AnyObject, selector: Sel, identifier: &NSUUID, block: *const c_void) -> TrailResult<()> {
    let send = message::message_send().ok_or_else(unavailable)?;
    // SAFETY: the signature was checked against the protocol: an object and a block.
    let send: unsafe extern "C-unwind" fn(*const AnyObject, Sel, *const NSUUID, *const c_void) =
        unsafe { std::mem::transmute(send) };
    // SAFETY: the receiver, the identifier and the block are live; the service copies the block.
    unsafe { send(receiver, selector, identifier, block) };
    Ok(())
}

impl IosSimulatorAudioPort for CoreSimulatorAudioPort {
    fn read(&self) -> TrailResult<IosSimulatorAudioState> {
        pooled(|| {
            // Read the guest input last to keep the ownership check adjacent to the write.
            let default_input = self.string(sel!(effectiveDefaultInputDeviceUID));
            let output = self.string(sel!(guestOutputHostDeviceUID)).filter(|uid| !uid.is_empty());
            let input = self.string(sel!(guestInputHostDeviceUID)).filter(|uid| !uid.is_empty());
            let (Some(output), Some(input)) = (output, input) else { return Err(unavailable()) };
            Ok(IosSimulatorAudioState { input, output, default_input })
        })
    }

    fn observe(&self, on_change: SelectionChanged) -> TrailResult<()> {
        pooled(|| {
            let identifiers = [NSUUID::UUID(), NSUUID::UUID()];
            let selected: Arc<SelectionChanged> = Arc::new(on_change);
            let available = selected.clone();
            let selection = RcBlock::with_encoding::<_, _, _, IntegerAndObjectBlock<NSString>>(
                move |scope: usize, uid: *mut NSString| {
                    if scope == INPUT_SCOPE {
                        // SAFETY: the service lends the string, or nil, for the call.
                        selected(unsafe { uid.as_ref() }.map(NSString::to_string));
                    }
                },
            );
            let devices =
                RcBlock::with_encoding::<_, _, _, ObjectBlock<NSArray>>(move |_: *mut NSArray| available(None));
            register(
                &self.descriptor,
                sel!(registerCallbackWithUUID:selectedDeviceUIDChangedCallback:),
                &identifiers[0],
                RcBlock::as_ptr(&selection).cast_const().cast(),
            )?;
            register(
                &self.descriptor,
                sel!(registerCallbackWithUUID:availableDevicesChangedCallback:),
                &identifiers[1],
                RcBlock::as_ptr(&devices).cast_const().cast(),
            )?;
            *self.observers.lock().unwrap_or_else(PoisonError::into_inner) = Some(identifiers);
            Ok(())
        })
    }

    fn stop_observing(&self) {
        let identifiers = self.observers.lock().unwrap_or_else(PoisonError::into_inner).take();
        pooled(|| {
            for identifier in identifiers.iter().flatten() {
                let identifier: *const NSUUID = &**identifier;
                message::send_object(&self.descriptor, sel!(unregisterCallbackWithUUID:), identifier.cast());
            }
        });
    }

    fn route_input(&self, uid: &str, queue: &DispatchQueue, completion: RouteCompletion) -> TrailResult<()> {
        const FAILED: &str = "The simulator could not switch audio inputs. Check the input on the Mac and try again.";
        self.route(INPUT_SCOPE, FAILED, uid, queue, completion)
    }

    fn route_output(&self, uid: &str, queue: &DispatchQueue, completion: RouteCompletion) -> TrailResult<()> {
        const FAILED: &str = "The simulator could not switch sound outputs. Check the output on the Mac and try again.";
        self.route(OUTPUT_SCOPE, FAILED, uid, queue, completion)
    }
}

impl Drop for CoreSimulatorAudioPort {
    fn drop(&mut self) {
        self.stop_observing();
    }
}
