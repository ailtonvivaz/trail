//! The Mac's microphone through AVFoundation.

use std::sync::Arc;

use block2::RcBlock;
use dispatch2::{DispatchQueue, DispatchRetained};
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool, NSObjectProtocol, ProtocolObject};
use objc2::{AllocAnyThread, DefinedClass, define_class, msg_send};
use objc2_av_foundation::{
    AVAuthorizationStatus, AVCaptureAudioDataOutput, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureConnection,
    AVCaptureDevice, AVCaptureDeviceInput, AVCaptureDeviceWasDisconnectedNotification, AVCaptureOutput,
    AVCaptureSession, AVCaptureSessionDidStopRunningNotification, AVCaptureSessionRuntimeErrorNotification,
    AVCaptureSessionWasInterruptedNotification, AVMediaTypeAudio,
};
use objc2_avf_audio::{
    AVFormatIDKey, AVLinearPCMBitDepthKey, AVLinearPCMIsBigEndianKey, AVLinearPCMIsFloatKey,
    AVLinearPCMIsNonInterleaved, AVNumberOfChannelsKey, AVSampleRateKey,
};
use objc2_core_audio_types::kAudioFormatLinearPCM;
use objc2_core_media::CMSampleBuffer;
use objc2_foundation::{NSDictionary, NSNotification, NSNotificationCenter, NSNumber, NSObject, NSString};
use trail_ios_toolchain::native::pooled;

/// Headerless mono PCM, in capture order.
pub(crate) type CapturedPcm = Arc<dyn Fn(&[u8]) + Send + Sync>;

/// The Mac's microphone authorization; reading it never asks.
pub(crate) fn microphone_authorization() -> &'static str {
    pooled(|| {
        // SAFETY: the constant is a string the framework owns.
        let Some(audio) = (unsafe { AVMediaTypeAudio }) else { return "restricted" };
        // SAFETY: a class method that only reads, with a media type it accepts.
        match unsafe { AVCaptureDevice::authorizationStatusForMediaType(audio) } {
            AVAuthorizationStatus::Authorized => "authorized",
            AVAuthorizationStatus::NotDetermined => "notDetermined",
            AVAuthorizationStatus::Denied => "denied",
            _ => "restricted",
        }
    })
}

/// Shows the system's prompt when the person was never asked; `answered` runs once they answer.
pub(crate) fn request_microphone_access(answered: impl Fn() + Send + 'static) {
    pooled(|| {
        // SAFETY: the constant is a string the framework owns.
        let Some(audio) = (unsafe { AVMediaTypeAudio }) else { return };
        let handler = RcBlock::new(move |_granted: Bool| answered());
        // SAFETY: the framework copies the handler and calls it on a queue of its own.
        unsafe { AVCaptureDevice::requestAccessForMediaType_completionHandler(audio, &handler) };
    });
}

struct DelegateState {
    on_pcm: CapturedPcm,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements and the class does not implement Drop.
    #[unsafe(super(NSObject))]
    #[ivars = DelegateState]
    struct SampleDelegate;

    // SAFETY: NSObjectProtocol has no requirements beyond NSObject's.
    unsafe impl NSObjectProtocol for SampleDelegate {}

    // SAFETY: the method's signature is the protocol's.
    unsafe impl AVCaptureAudioDataOutputSampleBufferDelegate for SampleDelegate {
        #[unsafe(method(captureOutput:didOutputSampleBuffer:fromConnection:))]
        fn did_output(
            &self,
            _output: &AVCaptureOutput,
            sample_buffer: &CMSampleBuffer,
            _connection: &AVCaptureConnection,
        ) {
            // SAFETY: the sample buffer is alive for the length of this call.
            let Some(block) = (unsafe { sample_buffer.data_buffer() }) else { return };
            // SAFETY: the block buffer is retained above.
            let count = unsafe { block.data_length() };
            if count == 0 {
                return;
            }
            let mut data = vec![0_u8; count];
            let Some(destination) = std::ptr::NonNull::new(data.as_mut_ptr()) else { return };
            // SAFETY: the destination is `count` bytes long.
            if unsafe { block.copy_data_bytes(0, count, destination.cast()) } == 0 {
                (self.ivars().on_pcm)(&data);
            }
        }
    }
);

impl SampleDelegate {
    fn new(on_pcm: CapturedPcm) -> Retained<Self> {
        let this = Self::alloc().set_ivars(DelegateState { on_pcm });
        // SAFETY: NSObject's init on a freshly allocated instance with its ivars set.
        unsafe { msg_send![super(this), init] }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CaptureError {
    /// The chosen input is not connected.
    InputGone,
    Unavailable,
}

type Observer = Retained<ProtocolObject<dyn NSObjectProtocol>>;

/// A running capture session, stopped when dropped.
pub(crate) struct CaptureSession {
    session: Retained<AVCaptureSession>,
    output: Retained<AVCaptureAudioDataOutput>,
    _delegate: Retained<SampleDelegate>,
    _queue: DispatchRetained<DispatchQueue>,
    observers: Vec<Observer>,
}

// SAFETY: AVCaptureSession and its outputs may be stopped from any thread, and the owner holds
// this value behind a lock.
unsafe impl Send for CaptureSession {}

impl CaptureSession {
    /// Starts capturing `input` (none: the default input). `failed` runs on each notification that
    /// the capture stopped on its own, on the stack that posted it. The caller checks access first.
    pub(crate) fn start(
        input: Option<&str>,
        sample_rate: u32,
        on_pcm: CapturedPcm,
        failed: Arc<dyn Fn() + Send + Sync>,
    ) -> Result<Self, CaptureError> {
        pooled(|| start(input, sample_rate, on_pcm, &failed))
    }
}

fn start(
    input: Option<&str>,
    sample_rate: u32,
    on_pcm: CapturedPcm,
    failed: &Arc<dyn Fn() + Send + Sync>,
) -> Result<CaptureSession, CaptureError> {
    let chosen = input.and_then(|id| {
        // SAFETY: looks a device up by its id.
        unsafe { AVCaptureDevice::deviceWithUniqueID(&NSString::from_str(id)) }
    });
    if input.is_some() && chosen.is_none() {
        return Err(CaptureError::InputGone);
    }
    let device = chosen
        .or_else(|| {
            // SAFETY: the constant is a string the framework owns, a media type the method accepts.
            unsafe { AVMediaTypeAudio.and_then(|audio| AVCaptureDevice::defaultDeviceWithMediaType(audio)) }
        })
        .ok_or(CaptureError::Unavailable)?;
    // SAFETY: the device is alive; failure comes back as an error.
    let device_input =
        unsafe { AVCaptureDeviceInput::deviceInputWithDevice_error(&device) }.map_err(|_| CaptureError::Unavailable)?;
    // SAFETY: a new session, configured only from this thread.
    let session = unsafe { AVCaptureSession::new() };
    // SAFETY: the input is added only when the session accepts it.
    unsafe {
        if !session.canAddInput(&device_input) {
            return Err(CaptureError::Unavailable);
        }
        session.addInput(&device_input);
    }
    // SAFETY: a new output.
    let output = unsafe { AVCaptureAudioDataOutput::new() };
    let settings = audio_settings(sample_rate).ok_or(CaptureError::Unavailable)?;
    // SAFETY: the keys are the audio settings keys and the values are numbers, as the output takes.
    unsafe { output.setAudioSettings(Some(&settings)) };
    // SAFETY: the output is added only when the session accepts it.
    unsafe {
        if !session.canAddOutput(&output) {
            return Err(CaptureError::Unavailable);
        }
        session.addOutput(&output);
    }
    let delegate = SampleDelegate::new(on_pcm);
    let queue = DispatchQueue::new("trail.microphone.host", None);
    // SAFETY: the delegate outlives its registration, and the queue is serial as required.
    unsafe { output.setSampleBufferDelegate_queue(Some(ProtocolObject::from_ref(&*delegate)), Some(&queue)) };
    let observers = observe(&session, &device, failed);
    let capture = CaptureSession { session, output, _delegate: delegate, _queue: queue, observers };
    // SAFETY: the session is configured; a failure to run shows in `isRunning`.
    unsafe { capture.session.startRunning() };
    // SAFETY: a read of the session's state.
    if !unsafe { capture.session.isRunning() } {
        return Err(CaptureError::Unavailable);
    }
    Ok(capture)
}

fn as_object(number: &Retained<NSNumber>) -> &AnyObject {
    number
}

fn audio_settings(sample_rate: u32) -> Option<Retained<NSDictionary<NSString, AnyObject>>> {
    // SAFETY: the constants are strings the framework owns.
    let keys = unsafe {
        [
            AVFormatIDKey?,
            AVSampleRateKey?,
            AVNumberOfChannelsKey?,
            AVLinearPCMBitDepthKey?,
            AVLinearPCMIsFloatKey?,
            AVLinearPCMIsBigEndianKey?,
            AVLinearPCMIsNonInterleaved?,
        ]
    };
    let values = [
        NSNumber::new_u32(kAudioFormatLinearPCM),
        NSNumber::new_u32(sample_rate),
        NSNumber::new_u32(1),
        NSNumber::new_u32(16),
        NSNumber::new_bool(false),
        NSNumber::new_bool(false),
        NSNumber::new_bool(false),
    ];
    let values: Vec<&AnyObject> = values.iter().map(as_object).collect();
    Some(NSDictionary::from_slices(&keys, &values))
}

fn observe(
    session: &AVCaptureSession,
    device: &AVCaptureDevice,
    failed: &Arc<dyn Fn() + Send + Sync>,
) -> Vec<Observer> {
    let center = NSNotificationCenter::defaultCenter();
    // SAFETY: the constants are notification names the framework owns.
    let names = unsafe {
        [
            (AVCaptureSessionRuntimeErrorNotification, session as &AnyObject),
            (AVCaptureSessionWasInterruptedNotification, session as &AnyObject),
            (AVCaptureSessionDidStopRunningNotification, session as &AnyObject),
            (AVCaptureDeviceWasDisconnectedNotification, device as &AnyObject),
        ]
    };
    names
        .into_iter()
        .map(|(name, object)| {
            let failed = failed.clone();
            let block = RcBlock::new(move |_notification: std::ptr::NonNull<NSNotification>| failed());
            // SAFETY: the center copies the block, whose closure is `Send + Sync`, so it may run on
            // the thread that posts.
            unsafe { center.addObserverForName_object_queue_usingBlock(Some(name), Some(object), None, &block) }
        })
        .collect()
}

impl Drop for CaptureSession {
    fn drop(&mut self) {
        pooled(|| {
            let center = NSNotificationCenter::defaultCenter();
            for observer in &self.observers {
                let observer: &AnyObject = observer.as_ref();
                // SAFETY: the token the center returned for this observation.
                unsafe { center.removeObserver(observer) };
            }
            // SAFETY: clears the delegate before the session stops.
            unsafe {
                self.output.setSampleBufferDelegate_queue(None, None);
                self.session.stopRunning();
            }
        });
    }
}
