use std::ffi::c_void;

use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, Sel};
use objc2::sel;
use objc2_core_foundation::{CFRetained, CFType};
use objc2_foundation::{NSArray, NSSet, NSString, NSUUID};
use objc2_io_surface::IOSurfaceRef;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::{
    EmptyBlock, IosSimulatorPrivateFrameworks, ObjectBlock, TwoObjectsBlock, platform_class, pooled,
};
use trail_ios_toolchain::{IosSimulatorToolchainResolver, LOG};

use super::message;
use super::surface::Surface;
use crate::stream::{
    CallbackQueue, FramebufferCallback, RuntimeObject, RuntimeRegistration, SimulatorKitFramebufferRuntime,
};

/// A private object. CoreSimulator's and SimulatorKit's objects are used from any thread by
/// Apple's own tools.
struct Object(Retained<AnyObject>);

// SAFETY: see the type's documentation; retain and release are atomic.
unsafe impl Send for Object {}
// SAFETY: as above.
unsafe impl Sync for Object {}

/// Both callback registrations of a display and their blocks, which SimulatorKit does not
/// document the ownership of.
struct Callbacks {
    screen: Retained<NSUUID>,
    damage: Retained<NSUUID>,
    _blocks: Blocks,
}

struct Blocks {
    _frame: RcBlock<dyn Fn()>,
    _surfaces: RcBlock<dyn Fn(*mut AnyObject, *mut AnyObject)>,
    _properties: RcBlock<dyn Fn(*mut AnyObject)>,
    _damage: RcBlock<dyn Fn(*mut AnyObject)>,
}

// SAFETY: the blocks are only kept alive here; their captures are `Send + Sync` callbacks.
unsafe impl Send for Blocks {}
// SAFETY: as above.
unsafe impl Sync for Blocks {}

fn unavailable(message: &str, selector: Option<Sel>) -> TrailError {
    let error = TrailError::new(TrailErrorCode::CapabilityUnavailable, message.to_owned());
    match selector {
        Some(selector) => error.detail("selector", selector.name().to_string_lossy().into_owned()),
        None => error,
    }
}

fn wrap(object: Retained<AnyObject>) -> RuntimeObject {
    std::sync::Arc::new(Object(object))
}

fn unwrap(object: &RuntimeObject) -> TrailResult<&AnyObject> {
    object
        .downcast_ref::<Object>()
        .map(|object| &*object.0)
        .ok_or_else(|| unavailable("SimulatorKit returned an unknown object.", None))
}

/// The object a getter of `object` returns, or a capability failure when it is gone.
fn required(object: &AnyObject, selector: Sel, message: &str) -> TrailResult<Retained<AnyObject>> {
    if !message::responds(object, selector) {
        return Err(unavailable(message, Some(selector)));
    }
    message::get(object, selector).ok_or_else(|| unavailable(message, Some(selector)))
}

fn collection(object: &AnyObject, selector: Sel, message: &str) -> TrailResult<Vec<Retained<AnyObject>>> {
    let value = required(object, selector, message)?;
    if let Some(array) = value.downcast_ref::<NSArray>() {
        return Ok(array.to_vec());
    }
    if let Some(set) = value.downcast_ref::<NSSet>() {
        return Ok(set.allObjects().to_vec());
    }
    Err(unavailable(message, Some(selector)))
}

/// CoreSimulator and SimulatorKit of the selected Xcode, in this process.
#[derive(Default)]
pub struct LiveSimulatorKitRuntime {
    resolver: IosSimulatorToolchainResolver,
}

impl SimulatorKitFramebufferRuntime for LiveSimulatorKitRuntime {
    fn load_frameworks(&self) -> TrailResult<String> {
        pooled(|| {
            let frameworks = IosSimulatorPrivateFrameworks::load_active(true, &self.resolver)
                .map_err(|error| error.trail_error(TrailErrorCode::CapabilityUnavailable))?;
            Ok(frameworks.toolchain.developer_directory.to_string_lossy().into_owned())
        })
    }

    fn resolve_device(&self, udid: &str, developer_directory: &str) -> TrailResult<Option<RuntimeObject>> {
        pooled(|| {
            let class: &AnyClass = platform_class(c"SimServiceContext")
                .ok_or_else(|| unavailable("CoreSimulator did not expose SimServiceContext.", None))?;
            let shared = sel!(sharedServiceContextForDeveloperDir:error:);
            if !message::class_responds(class, shared) {
                return Err(unavailable("CoreSimulator changed the shared service-context selector.", Some(shared)));
            }
            let send = message::message_send()
                .ok_or_else(|| unavailable("CoreSimulator could not create its shared service context.", None))?;
            let directory = NSString::from_str(developer_directory);
            // SAFETY: the signature is that of the selector, checked above: an object, an object
            // and an error out-pointer that may be null, returning an autoreleased object or nil.
            let send: unsafe extern "C-unwind" fn(
                *const AnyClass,
                Sel,
                *const NSString,
                *mut *mut AnyObject,
            ) -> *mut AnyObject = unsafe { std::mem::transmute(send) };
            // SAFETY: the class and the string are live.
            let context = unsafe { Retained::retain(send(class, shared, &*directory, std::ptr::null_mut())) }
                .ok_or_else(|| unavailable("CoreSimulator could not create its shared service context.", None))?;

            let default_set = sel!(defaultDeviceSetWithError:);
            if !message::responds(&context, default_set) {
                return Err(unavailable("CoreSimulator changed the default device-set selector.", Some(default_set)));
            }
            let send = message::message_send()
                .ok_or_else(|| unavailable("CoreSimulator could not resolve its default device set.", None))?;
            // SAFETY: the signature is that of the selector: an error out-pointer that may be
            // null, returning an autoreleased object or nil.
            let send: unsafe extern "C-unwind" fn(*const AnyObject, Sel, *mut *mut AnyObject) -> *mut AnyObject =
                unsafe { std::mem::transmute(send) };
            // SAFETY: `context` is live.
            let set = unsafe { Retained::retain(send(&*context, default_set, std::ptr::null_mut())) }
                .ok_or_else(|| unavailable("CoreSimulator could not resolve its default device set.", None))?;

            let devices = collection(&set, sel!(devices), "CoreSimulator devices are unavailable.")?;
            let selector = sel!(UDID);
            for device in devices {
                if !message::responds(&device, selector) {
                    return Err(unavailable("CoreSimulator changed the device UDID selector.", Some(selector)));
                }
                let Some(value) = message::get(&device, selector) else { continue };
                let candidate = value.downcast_ref::<NSUUID>().map(|uuid| uuid.UUIDString().to_string());
                if candidate.is_some_and(|candidate| candidate.eq_ignore_ascii_case(udid)) {
                    return Ok(Some(wrap(device)));
                }
            }
            Ok(None)
        })
    }

    fn device_state(&self, device: &RuntimeObject) -> TrailResult<String> {
        let device = unwrap(device)?;
        pooled(|| {
            let value = required(device, sel!(stateString), "CoreSimulator changed the device-state selector.")?;
            message::describe(&value)
                .ok_or_else(|| unavailable("CoreSimulator changed the device-state selector.", Some(sel!(stateString))))
        })
    }

    fn io_client(&self, device: &RuntimeObject) -> TrailResult<RuntimeObject> {
        let device = unwrap(device)?;
        pooled(|| {
            required(device, sel!(io), "SimulatorKit did not expose device IO for framebuffer capture.").map(wrap)
        })
    }

    fn framebuffer_descriptors(&self, io_client: &RuntimeObject) -> TrailResult<Vec<RuntimeObject>> {
        let io_client = unwrap(io_client)?;
        pooled(|| {
            let update = sel!(updateIOPorts);
            if !message::responds(io_client, update) {
                return Err(unavailable("SimulatorKit changed the IO-port update selector.", Some(update)));
            }
            message::send(io_client, update);
            let ports =
                collection(io_client, sel!(deviceIOPorts), "SimulatorKit framebuffer IO ports are unavailable.")?;
            let port_identifier = sel!(portIdentifier);
            let descriptor_selector = sel!(descriptor);
            let mut descriptors = Vec::new();
            let mut identified = 0;
            for port in &ports {
                // Not every IO port kind carries an identifier (Xcode 27.2): such a port is not
                // the display, so it is skipped; only when no port answers has the selector
                // drifted.
                if !message::responds(port, port_identifier) {
                    continue;
                }
                let Some(identifier) = message::get(port, port_identifier) else { continue };
                identified += 1;
                if message::describe(&identifier).as_deref() != Some("com.apple.framebuffer.display") {
                    continue;
                }
                descriptors.push(wrap(required(
                    port,
                    descriptor_selector,
                    "SimulatorKit changed the framebuffer descriptor selector.",
                )?));
            }
            if identified == 0 && !ports.is_empty() {
                return Err(unavailable(
                    "SimulatorKit changed the IO-port identifier selector.",
                    Some(port_identifier),
                ));
            }
            // No display port on a booted device is a device-health fact, not a selector drift:
            // callers decide (the stream reports it, the display probe heals it).
            Ok(descriptors)
        })
    }

    fn identifier(&self, descriptor: &RuntimeObject) -> String {
        match unwrap(descriptor) {
            Ok(object) => format!("{:p}", object),
            Err(_) => format!("{:p}", std::sync::Arc::as_ptr(descriptor)),
        }
    }

    fn framebuffer_surface(&self, descriptor: &RuntimeObject) -> TrailResult<Option<Surface>> {
        let descriptor = unwrap(descriptor)?;
        pooled(|| {
            let selector = sel!(framebufferSurface);
            if !message::responds(descriptor, selector) {
                return Err(unavailable("SimulatorKit changed the framebuffer-surface selector.", Some(selector)));
            }
            let Some(value) = message::get(descriptor, selector) else { return Ok(None) };
            let pointer = Retained::into_raw(value);
            // SAFETY: an Objective-C object is a Core Foundation object, and the reference
            // `into_raw` leaked is the one `CFRetained` takes over.
            let value: CFRetained<CFType> =
                unsafe { CFRetained::from_raw(std::ptr::NonNull::new_unchecked(pointer.cast::<CFType>())) };
            if !Surface::is_surface(&value) {
                return Err(unavailable("SimulatorKit returned an incompatible framebuffer surface.", None));
            }
            let surface = value
                .downcast::<IOSurfaceRef>()
                .map_err(|_| unavailable("SimulatorKit returned an incompatible framebuffer surface.", None))?;
            Ok(Some(Surface::from_retained(surface)))
        })
    }

    fn register_callbacks(
        &self,
        descriptor: &RuntimeObject,
        callback_queue: &CallbackQueue,
        frame_changed: FramebufferCallback,
        topology_changed: FramebufferCallback,
    ) -> TrailResult<RuntimeRegistration> {
        let descriptor = unwrap(descriptor)?;
        let screen_selector = sel!(
            registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:
        );
        let damage_selector = sel!(registerCallbackWithUUID:damageRectanglesCallback:);
        pooled(|| {
            let supported = [
                screen_selector,
                damage_selector,
                sel!(unregisterScreenCallbacksWithUUID:),
                sel!(unregisterDamageRectanglesCallbackWithUUID:),
            ]
            .into_iter()
            .all(|selector| message::responds(descriptor, selector));
            let Some(send) = message::message_send().filter(|_| supported) else {
                return Err(unavailable("SimulatorKit screen callbacks are unavailable.", Some(screen_selector)));
            };
            let screen = NSUUID::new();
            let damage = NSUUID::new();
            // SimScreen's aggregate registration activates the remote display and owns topology.
            // SimDisplayRenderable's damage callback is the authoritative event for changed
            // pixels; unlike a one-shot current-frame read, it resumes after an arbitrarily long
            // idle period.
            let frame_block: RcBlock<dyn Fn()> = RcBlock::with_encoding::<_, _, _, EmptyBlock>(|| {});
            let surfaces = topology_changed.clone();
            let surfaces_block: RcBlock<dyn Fn(*mut AnyObject, *mut AnyObject)> =
                RcBlock::with_encoding::<_, _, _, TwoObjectsBlock<AnyObject, AnyObject>>(
                    move |_: *mut AnyObject, _: *mut AnyObject| surfaces(),
                );
            let properties_block: RcBlock<dyn Fn(*mut AnyObject)> =
                RcBlock::with_encoding::<_, _, _, ObjectBlock<AnyObject>>(move |_: *mut AnyObject| {
                    LOG.debug("SimulatorKit screen properties changed", &[]);
                    topology_changed();
                });
            let damage_block: RcBlock<dyn Fn(*mut AnyObject)> =
                RcBlock::with_encoding::<_, _, _, ObjectBlock<AnyObject>>(move |_: *mut AnyObject| frame_changed());
            let queue: *const c_void = std::ptr::from_ref(&**callback_queue).cast();

            // SAFETY: the signature is that of the screen registration, checked above: a UUID, a
            // queue and three blocks, returning nothing.
            let register_screen: unsafe extern "C-unwind" fn(
                *const AnyObject,
                Sel,
                *const NSUUID,
                *const c_void,
                *const c_void,
                *const c_void,
                *const c_void,
            ) = unsafe { std::mem::transmute(send) };
            // SAFETY: every argument is live; the blocks are kept by the returned registration.
            unsafe {
                register_screen(
                    descriptor,
                    screen_selector,
                    &*screen,
                    queue,
                    std::ptr::from_ref(&*frame_block).cast(),
                    std::ptr::from_ref(&*surfaces_block).cast(),
                    std::ptr::from_ref(&*properties_block).cast(),
                );
            }
            // SAFETY: the signature is that of the damage registration: a UUID and a block.
            let register_damage: unsafe extern "C-unwind" fn(*const AnyObject, Sel, *const NSUUID, *const c_void) =
                unsafe { std::mem::transmute(send) };
            // SAFETY: as above.
            unsafe {
                register_damage(descriptor, damage_selector, &*damage, std::ptr::from_ref(&*damage_block).cast());
            }
            let callbacks: RuntimeRegistration = Box::new(Callbacks {
                screen,
                damage,
                _blocks: Blocks {
                    _frame: frame_block,
                    _surfaces: surfaces_block,
                    _properties: properties_block,
                    _damage: damage_block,
                },
            });
            Ok(callbacks)
        })
    }

    fn unregister_callbacks(&self, descriptor: &RuntimeObject, registration: &RuntimeRegistration) -> TrailResult<()> {
        let descriptor = unwrap(descriptor)?;
        let screen_selector = sel!(unregisterScreenCallbacksWithUUID:);
        let damage_selector = sel!(unregisterDamageRectanglesCallbackWithUUID:);
        pooled(|| {
            let callbacks = registration
                .downcast_ref::<Callbacks>()
                .filter(|_| {
                    message::responds(descriptor, screen_selector) && message::responds(descriptor, damage_selector)
                })
                .ok_or_else(|| {
                    unavailable("SimulatorKit changed the screen-callback unregister selector.", Some(screen_selector))
                })?;
            message::send_object(descriptor, damage_selector, std::ptr::from_ref(&*callbacks.damage).cast());
            message::send_object(descriptor, screen_selector, std::ptr::from_ref(&*callbacks.screen).cast());
            Ok(())
        })
    }
}
