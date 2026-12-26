use std::ffi::c_void;

use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool};
use objc2::{AnyThread, DefinedClass, define_class, msg_send};
use objc2_av_foundation::{
    AVAuthorizationStatus, AVCaptureDevice, AVCaptureDeviceDiscoverySession, AVCaptureDevicePosition,
    AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeContinuityCamera, AVCaptureDeviceTypeDeskViewCamera,
    AVCaptureDeviceTypeExternal, AVMediaTypeVideo,
};
use objc2_foundation::{
    NSArray, NSDictionary, NSKeyValueObservingOptions, NSObject, NSObjectNSKeyValueObserverRegistration as _, NSString,
};
use tokio::sync::oneshot;
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_ios_toolchain::native::pooled;

use crate::LOG;
use crate::camera_host_catalog::{CameraHostAuthorization, CameraHostDevice, CameraHostDeviceKind};

/// CoreMediaIO's `'virt'` transport.
const VIRTUAL_TRANSPORT: i32 = 0x7669_7274;

pub fn authorization() -> CameraHostAuthorization {
    pooled(|| {
        // SAFETY: a constant of AVFoundation.
        let Some(video) = (unsafe { AVMediaTypeVideo }) else { return CameraHostAuthorization::Restricted };
        // SAFETY: reading the status has no side effect.
        match unsafe { AVCaptureDevice::authorizationStatusForMediaType(video) } {
            AVAuthorizationStatus::Authorized => CameraHostAuthorization::Authorized,
            AVAuthorizationStatus::Denied => CameraHostAuthorization::Denied,
            AVAuthorizationStatus::NotDetermined => CameraHostAuthorization::NotDetermined,
            _ => CameraHostAuthorization::Restricted,
        }
    })
}

/// Shows the macOS camera prompt and waits for the answer.
pub async fn request_access() {
    let (sender, answered) = oneshot::channel::<()>();
    pooled(|| {
        // SAFETY: a constant of AVFoundation.
        let Some(video) = (unsafe { AVMediaTypeVideo }) else { return };
        let sender = std::sync::Mutex::new(Some(sender));
        let handler = RcBlock::new(move |_granted: Bool| {
            if let Some(sender) = sender.lock().ok().and_then(|mut sender| sender.take()) {
                // The receiver is gone when the caller stopped waiting.
                let _ = sender.send(());
            }
        });
        // SAFETY: the block is copied by AVFoundation and captures only a `Send` sender.
        unsafe { AVCaptureDevice::requestAccessForMediaType_completionHandler(video, &handler) };
    });
    if answered.await.is_err() {
        LOG.debug("The camera access request ended without an answer", &[]);
    }
}

fn discovery_session() -> Option<Retained<AVCaptureDeviceDiscoverySession>> {
    // SAFETY: constants of AVFoundation.
    unsafe {
        let types = NSArray::from_slice(&[
            AVCaptureDeviceTypeBuiltInWideAngleCamera,
            AVCaptureDeviceTypeExternal,
            AVCaptureDeviceTypeContinuityCamera,
            AVCaptureDeviceTypeDeskViewCamera,
        ]);
        Some(AVCaptureDeviceDiscoverySession::discoverySessionWithDeviceTypes_mediaType_position(
            &types,
            Some(AVMediaTypeVideo?),
            AVCaptureDevicePosition::Unspecified,
        ))
    }
}

pub fn devices() -> Vec<CameraHostDevice> {
    pooled(|| {
        let Some(session) = discovery_session() else { return Vec::new() };
        // SAFETY: the session is live.
        let devices = unsafe { session.devices() };
        devices
            .iter()
            .map(|device| {
                // SAFETY: property reads of a live device.
                unsafe {
                    CameraHostDevice {
                        id: device.uniqueID().to_string(),
                        name: device.localizedName().to_string(),
                        kind: kind(&device),
                    }
                }
            })
            .collect()
    })
}

fn kind(device: &AVCaptureDevice) -> CameraHostDeviceKind {
    // SAFETY: property reads of a live device and constants of AVFoundation.
    unsafe {
        if device.transportType() == VIRTUAL_TRANSPORT {
            return CameraHostDeviceKind::Virtual;
        }
        let device_type = device.deviceType();
        if *device_type == *AVCaptureDeviceTypeBuiltInWideAngleCamera {
            CameraHostDeviceKind::BuiltIn
        } else if *device_type == *AVCaptureDeviceTypeContinuityCamera {
            CameraHostDeviceKind::Continuity
        } else if *device_type == *AVCaptureDeviceTypeDeskViewCamera {
            CameraHostDeviceKind::DeskView
        } else {
            CameraHostDeviceKind::External
        }
    }
}

pub fn default_device_id() -> Option<String> {
    pooled(|| {
        // SAFETY: a constant of AVFoundation, then a property read of the device it returns.
        unsafe {
            let device = AVCaptureDevice::defaultDeviceWithMediaType(AVMediaTypeVideo?)?;
            Some(device.uniqueID().to_string())
        }
    })
}

define_class!(
    // SAFETY: `NSObject` has no subclassing requirements and the class implements no `Drop`.
    #[unsafe(super(NSObject))]
    #[name = "TrailCameraDevicesObserver"]
    #[ivars = EventSender<()>]
    struct DevicesObserver;

    impl DevicesObserver {
        #[unsafe(method(observeValueForKeyPath:ofObject:change:context:))]
        fn observe_value(
            &self,
            _key_path: Option<&NSString>,
            _object: Option<&AnyObject>,
            _change: Option<&NSDictionary<NSString, AnyObject>>,
            _context: *mut c_void,
        ) {
            self.ivars().send(());
        }
    }
);

struct Observation {
    session: Retained<AVCaptureDeviceDiscoverySession>,
    observer: Retained<DevicesObserver>,
}

// SAFETY: both objects are only held and, once, unregistered; key-value observing registration may
// be removed from any thread and the observer's only state is a `Send + Sync` sender.
unsafe impl Send for Observation {}

impl Drop for Observation {
    fn drop(&mut self) {
        // SAFETY: the observer was added for this key path in `changes`, and is removed only here.
        pooled(|| unsafe {
            self.session.removeObserver_forKeyPath(&self.observer, &NSString::from_str("devices"));
        });
    }
}

pub fn changes() -> EventStream<()> {
    let (sender, stream) = event_stream(Buffering::Newest(1));
    pooled(|| {
        let Some(session) = discovery_session() else { return };
        let observer = DevicesObserver::alloc().set_ivars(sender.clone());
        // SAFETY: `init` is the designated initializer of `NSObject`.
        let observer: Retained<DevicesObserver> = unsafe { msg_send![super(observer), init] };
        // SAFETY: the observer outlives the registration, which `Observation` removes.
        unsafe {
            session.addObserver_forKeyPath_options_context(
                &observer,
                &NSString::from_str("devices"),
                NSKeyValueObservingOptions::New,
                std::ptr::null_mut(),
            );
        }
        let observation = Observation { session, observer };
        sender.on_termination(move |_| drop(observation));
    });
    stream
}
