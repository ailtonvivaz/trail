//! One Mac camera captured through AVFoundation.

use std::ptr::NonNull;
use std::sync::Arc;

use block2::RcBlock;
use dispatch2::{DispatchQueue, DispatchQueueAttr, DispatchRetained};
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol, ProtocolObject};
use objc2::{AnyThread, DefinedClass, define_class, msg_send};
use objc2_av_foundation::{
    AVCaptureConnection, AVCaptureDevice, AVCaptureDeviceInput, AVCaptureDeviceWasDisconnectedNotification,
    AVCaptureOutput, AVCaptureSession, AVCaptureSessionDidStopRunningNotification, AVCaptureSessionErrorKey,
    AVCaptureSessionRuntimeErrorNotification, AVCaptureSessionWasInterruptedNotification, AVCaptureVideoDataOutput,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVMediaTypeVideo,
};
use objc2_core_media::CMSampleBuffer;
use objc2_core_video::{CVPixelBuffer, kCVPixelBufferPixelFormatTypeKey, kCVPixelFormatType_32BGRA};
use objc2_foundation::{
    NSDictionary, NSError, NSNotification, NSNotificationCenter, NSNotificationName, NSNumber, NSObject, NSString,
};
use trail_ios_toolchain::native::pooled;

use crate::camera_runtime_error::IosCameraRuntimeError;

type FrameHandler = Box<dyn Fn(&CVPixelBuffer) + Send + Sync>;
type FailureHandler = Arc<dyn Fn(String) + Send + Sync>;

/// The unique id of the named camera, or of the default one; `None` when it is not there.
pub fn capture_device_id(requested: Option<&str>) -> Option<String> {
    pooled(|| {
        let device = match requested {
            Some(id) => device(id),
            // SAFETY: a constant of AVFoundation.
            None => unsafe { AVCaptureDevice::defaultDeviceWithMediaType(AVMediaTypeVideo?) },
        }?;
        // SAFETY: a property read of a live device.
        Some(unsafe { device.uniqueID() }.to_string())
    })
}

fn device(id: &str) -> Option<Retained<AVCaptureDevice>> {
    // SAFETY: looking a device up does not open it.
    unsafe { AVCaptureDevice::deviceWithUniqueID(&NSString::from_str(id)) }
}

define_class!(
    // SAFETY: `NSObject` has no subclassing requirements and the class implements no `Drop`.
    #[unsafe(super(NSObject))]
    #[name = "TrailCameraWebcamFrameDelegate"]
    #[ivars = FrameHandler]
    struct FrameDelegate;

    unsafe impl NSObjectProtocol for FrameDelegate {}

    unsafe impl AVCaptureVideoDataOutputSampleBufferDelegate for FrameDelegate {
        #[unsafe(method(captureOutput:didOutputSampleBuffer:fromConnection:))]
        fn capture_output(
            &self,
            _output: &AVCaptureOutput,
            sample: &CMSampleBuffer,
            _connection: &AVCaptureConnection,
        ) {
            // SAFETY: the sample is valid for the duration of the callback.
            if let Some(buffer) = unsafe { sample.image_buffer() } {
                (self.ivars())(&buffer);
            }
        }
    }
);

/// A configured capture of one camera. Dropping it stops the capture.
pub struct CaptureSession {
    session: Retained<AVCaptureSession>,
    output: Retained<AVCaptureVideoDataOutput>,
    queue: DispatchRetained<DispatchQueue>,
    _delegate: Retained<FrameDelegate>,
    observers: Vec<Retained<ProtocolObject<dyn NSObjectProtocol>>>,
}

// SAFETY: AVFoundation allows a session to be configured, started and stopped from any thread as
// long as the calls are not concurrent, which holds since this value has one owner at a time.
unsafe impl Send for CaptureSession {}

impl CaptureSession {
    /// Configures the capture of `device_id`. `on_frame` runs on a serial queue; `on_failure`
    /// hears the ways a running capture dies without Trail asking: a runtime error, an
    /// interruption (another app took the camera), the session stopping by itself (sleep, lock),
    /// and the camera being unplugged.
    pub fn new(
        device_id: &str,
        on_frame: FrameHandler,
        on_failure: FailureHandler,
    ) -> Result<Self, IosCameraRuntimeError> {
        let failed = |message: &str| IosCameraRuntimeError::ProducerFailed(message.to_owned());
        pooled(|| {
            let device = device(device_id).ok_or_else(|| {
                IosCameraRuntimeError::InvalidSource("The prepared host camera is no longer available".to_owned())
            })?;
            // SAFETY: the caller holds the camera grant and the device is live.
            let input = unsafe { AVCaptureDeviceInput::deviceInputWithDevice_error(&device) }
                .map_err(|error| failed(&error.localizedDescription().to_string()))?;
            let delegate = FrameDelegate::alloc().set_ivars(on_frame);
            // SAFETY: `init` is the designated initializer of `NSObject`.
            let delegate: Retained<FrameDelegate> = unsafe { msg_send![super(delegate), init] };
            let queue = DispatchQueue::new("br.com.trail.camera.webcam.frames", DispatchQueueAttr::SERIAL);
            // SAFETY: CoreVideo's key is a `CFString`, which is toll-free bridged to `NSString`.
            let key: &NSString = unsafe { &*std::ptr::from_ref(kCVPixelBufferPixelFormatTypeKey).cast::<NSString>() };
            let format = NSNumber::new_u32(kCVPixelFormatType_32BGRA);
            let format: &AnyObject = format.as_ref();
            let settings = NSDictionary::from_slices(&[key], &[format]);
            // SAFETY: every object is live; the session is configured before it runs.
            let (session, output) = unsafe {
                let session = AVCaptureSession::new();
                session.beginConfiguration();
                if !session.canAddInput(&input) {
                    session.commitConfiguration();
                    return Err(failed("Capture session rejected host camera input"));
                }
                session.addInput(&input);
                let output = AVCaptureVideoDataOutput::new();
                output.setVideoSettings(Some(&settings));
                output.setAlwaysDiscardsLateVideoFrames(true);
                output.setSampleBufferDelegate_queue(Some(ProtocolObject::from_ref(&*delegate)), Some(&queue));
                if !session.canAddOutput(&output) {
                    output.setSampleBufferDelegate_queue(None, None);
                    session.commitConfiguration();
                    return Err(failed("Capture session rejected BGRA output"));
                }
                session.addOutput(&output);
                session.commitConfiguration();
                (session, output)
            };
            let observers = observe(&session, &device, &on_failure);
            Ok(Self { session, output, queue, _delegate: delegate, observers })
        })
    }

    /// Starts the camera and says whether it runs. Blocks.
    pub fn start(&self) -> bool {
        // SAFETY: the session is configured.
        pooled(|| unsafe {
            self.session.startRunning();
            self.session.isRunning()
        })
    }
}

impl Drop for CaptureSession {
    fn drop(&mut self) {
        pooled(|| {
            let center = NSNotificationCenter::defaultCenter();
            for observer in self.observers.drain(..) {
                // SAFETY: the token came from this center.
                unsafe { center.removeObserver(observer.as_ref()) };
            }
            // SAFETY: the output and session are live.
            unsafe {
                self.output.setSampleBufferDelegate_queue(None, None);
                self.session.stopRunning();
            }
        });
        // A frame already being handled finishes before the delegate goes.
        self.queue.exec_sync(|| {});
    }
}

fn observe(
    session: &AVCaptureSession,
    device: &AVCaptureDevice,
    on_failure: &FailureHandler,
) -> Vec<Retained<ProtocolObject<dyn NSObjectProtocol>>> {
    // SAFETY: a property read of a live device.
    let camera = unsafe { device.localizedName() }.to_string();
    let session: &AnyObject = session.as_ref();
    let device: &AnyObject = device.as_ref();
    let add = |name: &NSNotificationName, object: &AnyObject, message: Box<dyn Fn(&NSNotification) -> String>| {
        let on_failure = on_failure.clone();
        let block = RcBlock::new(move |notification: NonNull<NSNotification>| {
            // SAFETY: the center passes a live notification for the duration of the block.
            on_failure(message(unsafe { notification.as_ref() }));
        });
        // SAFETY: the object is live and the block, run on the posting thread, captures only
        // values that may be used from any thread.
        unsafe {
            NSNotificationCenter::defaultCenter().addObserverForName_object_queue_usingBlock(
                Some(name),
                Some(object),
                None,
                &block,
            )
        }
    };
    // SAFETY: constants of AVFoundation.
    unsafe {
        vec![
            add(
                AVCaptureSessionRuntimeErrorNotification,
                session,
                Box::new(|notification| {
                    let description = notification
                        .userInfo()
                        .and_then(|info| info.objectForKey(AVCaptureSessionErrorKey))
                        .and_then(|error| error.downcast::<NSError>().ok())
                        .map_or_else(|| "unknown error".to_owned(), |error| error.localizedDescription().to_string());
                    format!("Host camera capture failed: {description}")
                }),
            ),
            add(
                AVCaptureSessionWasInterruptedNotification,
                session,
                Box::new(|_| "Host camera capture was interrupted".to_owned()),
            ),
            add(
                AVCaptureSessionDidStopRunningNotification,
                session,
                Box::new(|_| "Host camera capture stopped".to_owned()),
            ),
            add(
                AVCaptureDeviceWasDisconnectedNotification,
                device,
                Box::new(move |_| format!("Host camera '{camera}' was disconnected")),
            ),
        ]
    }
}
