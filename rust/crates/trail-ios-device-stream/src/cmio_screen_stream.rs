//! Screen stream of a physical iOS device up to the last CoreMediaIO version over USB, passing
//! through the device's own hardware-encoded H.264 (`avc1` + `avcC`, 4-byte length-prefixed AVCC)
//! with no host re-encoding.
//!
//! Why CoreMediaIO: iOS 26 refuses `com.apple.coredevice.displayservice` with `CoreDeviceError
//! 9021`, and the raw QuickTime USB interface is locked behind a private Apple entitlement.
//!
//! Inside a `.app` bundle macOS asks for Camera access before these streams, so the access already
//! on record is read first and the stream fails without it: nothing here can raise the system
//! prompt. The app explains why and asks only when the person says so.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use dispatch2::{DispatchQoS, DispatchQueue, DispatchQueueAttr, DispatchRetained};
use tokio::sync::{oneshot, watch};
use tokio::time::Instant;
use trail_ios_device_contracts::{
    IosDeviceMediaFailure, IosDevicePixelSize, IosDeviceStream, IosDeviceStreamEvent, IosDeviceStreamEventHandler,
    PhysicalDeviceMirroring,
};
use trail_logging::{Area, LogValue, Logger};
use trail_stream::ScreenStreamCodec;

use crate::native::{
    CameraAuthorization, CmioAliveListener, CmioBufferQueue, CmioObjectId, CmioPicture, IosDeviceCmioCallbackTarget,
    PROPERTY_DEVICE_UID, PROPERTY_MODEL_UID, PROPERTY_NAME, allow_screen_capture_devices, camera_authorization,
    device_ids, device_is_alive, input_stream_ids, start_stream, stop_stream, string_property,
};

static LOG: Logger = Logger::new(Area::Ios, "device-cmio-stream");

/// Set once per process, and only when a USB mirror through CoreMediaIO is actually requested (the
/// property exposes every USB-connected iOS device to CoreMediaIO).
static SCREEN_CAPTURE_ALLOWED: AtomicBool = AtomicBool::new(false);

/// How long we wait for CoreMediaIO to publish the USB device after enabling the property.
const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(5);

/// Told how long the device may drop off USB while it switches its USB configuration.
pub type IosDeviceUsbModeTransition = Arc<dyn Fn(Duration) + Send + Sync>;

#[derive(Clone, PartialEq, Eq)]
struct ConfigKey {
    codec: ScreenStreamCodec,
    data: Vec<u8>,
    width: i64,
    height: i64,
}

#[derive(Default)]
struct StreamState {
    closed: bool,
    ended_emitted: bool,
    has_received_frame: bool,
    last_config: Option<ConfigKey>,
    last_sync_unit: Option<(Bytes, u32)>,
}

/// What the callbacks on the drain queue reach.
struct Inner {
    udid: String,
    events: IosDeviceStreamEventHandler,
    state: Mutex<StreamState>,
    /// `true` once a frame arrived or the stream closed.
    first_frame: watch::Sender<bool>,
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, StreamState> {
        // Every update leaves the fields consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn drain(&self, queue: &CmioBufferQueue) {
        while let Some(sample) = queue.dequeue() {
            if self.lock().closed {
                continue;
            }
            if let Some(picture) = sample.picture() {
                self.process(picture);
            }
        }
    }

    fn process(&self, picture: CmioPicture) {
        let CmioPicture { codec, width, height, configuration, payload, is_sync, seconds } = picture;
        if let Some(data) = configuration {
            let key = ConfigKey { codec, data, width, height };
            let changed = {
                let mut state = self.lock();
                let changed = !state.closed && state.last_config.as_ref() != Some(&key);
                if changed {
                    state.last_config = Some(key.clone());
                    state.last_sync_unit = None;
                }
                changed
            };
            if changed {
                (self.events)(configuration_event(&key));
            }
        }

        let Some(payload) = payload.map(Bytes::from) else { return };
        let rtp_timestamp = rtp_timestamp(seconds.unwrap_or(0.0));
        let first = {
            let mut state = self.lock();
            if is_sync {
                state.last_sync_unit = Some((payload.clone(), rtp_timestamp));
            }
            !std::mem::replace(&mut state.has_received_frame, true)
        };
        if first {
            self.first_frame.send_replace(true);
        }
        if self.lock().closed {
            return;
        }
        (self.events)(IosDeviceStreamEvent::AccessUnit { data: payload, is_sync, rtp_timestamp });
    }

    fn emit_ended_once(&self, detail: &str) {
        {
            let mut state = self.lock();
            if state.closed || state.ended_emitted {
                return;
            }
            state.ended_emitted = true;
        }
        (self.events)(IosDeviceStreamEvent::Ended(detail.to_owned()));
    }
}

fn configuration_event(key: &ConfigKey) -> IosDeviceStreamEvent {
    IosDeviceStreamEvent::CodecConfiguration {
        codec: key.codec,
        data: key.data.clone(),
        visible_pixels: IosDevicePixelSize { width: key.width, height: key.height },
    }
}

/// The 90 kHz timestamp of a presentation time, wrapping as RTP's does.
fn rtp_timestamp(seconds: f64) -> u32 {
    (seconds * 90_000.0).round() as i64 as u32
}

pub struct IosDeviceCmioScreenStream {
    inner: Arc<Inner>,
    device: CmioObjectId,
    stream: CmioObjectId,
    queue: Arc<CmioBufferQueue>,
    drain_queue: DispatchRetained<DispatchQueue>,
    on_usb_mode_transition: IosDeviceUsbModeTransition,
    alive_listener: Mutex<Option<CmioAliveListener>>,
    /// The queue's callback holds its own reference, released with `queue`.
    callback_target: Arc<IosDeviceCmioCallbackTarget>,
}

impl IosDeviceCmioScreenStream {
    pub async fn open(
        udid: &str,
        device_name: &str,
        on_usb_mode_transition: IosDeviceUsbModeTransition,
        events: IosDeviceStreamEventHandler,
    ) -> Result<Arc<Self>, IosDeviceMediaFailure> {
        check_camera_authorization()?;
        blocking(enable_screen_capture_devices_if_needed).await?;
        let device = discover_device_id(udid, device_name, DISCOVERY_TIMEOUT).await?;
        let udid = udid.to_owned();
        blocking(move || Self::start(udid, device, on_usb_mode_transition, events)).await?.map(Arc::new)
    }

    fn start(
        udid: String,
        device: CmioObjectId,
        on_usb_mode_transition: IosDeviceUsbModeTransition,
        events: IosDeviceStreamEventHandler,
    ) -> Result<Self, IosDeviceMediaFailure> {
        let attributes = DispatchQueueAttr::with_qos_class(DispatchQueueAttr::SERIAL, DispatchQoS::UserInteractive, 0);
        let drain_queue = DispatchQueue::new(&format!("trail.ios.cmio.drain.{udid}"), Some(&attributes));
        let stream = first_input_stream_id(device)?;

        // The altered callback only signals the target, which drains on our serial queue without
        // ever blocking CoreMediaIO's producer thread.
        let callback_target = Arc::new(IosDeviceCmioCallbackTarget::default());
        let queue = CmioBufferQueue::copy(stream, &callback_target).map_err(|status| {
            LOG.debug(
                "CMIOStreamCopyBufferQueue failed",
                &[("device", LogValue::id(&udid)), ("status", LogValue::public(status))],
            );
            IosDeviceMediaFailure::Unavailable("The USB screen capture stream could not be opened.".to_owned())
        })?;
        let queue = Arc::new(queue);
        let inner = Arc::new(Inner {
            udid,
            events,
            state: Mutex::new(StreamState::default()),
            first_frame: watch::Sender::new(false),
        });

        let (weak_inner, weak_queue) = (Arc::downgrade(&inner), Arc::downgrade(&queue));
        callback_target.arm(&drain_queue, move || {
            if let (Some(inner), Some(queue)) = (weak_inner.upgrade(), weak_queue.upgrade()) {
                inner.drain(&queue);
            }
        });

        // Observe device disconnect so cable unplug ends the stream without waiting for a timeout.
        let weak_inner = Arc::downgrade(&inner);
        let listener = CmioAliveListener::add(device, drain_queue.clone(), move || {
            if let Some(inner) = weak_inner.upgrade()
                && !device_is_alive(device)
            {
                inner.emit_ended_once("USB screen capture device disconnected");
            }
        });
        let listener = match listener {
            Ok(listener) => Some(listener),
            Err(status) => {
                LOG.debug(
                    "CMIO alive listener could not be attached",
                    &[("device", LogValue::id(&inner.udid)), ("status", LogValue::public(status))],
                );
                None
            }
        };

        LOG.debug(
            "CMIO raw H.264 stream starting",
            &[
                ("device", LogValue::id(&inner.udid)),
                ("cmioDevice", LogValue::public(device)),
                ("cmioStream", LogValue::public(stream)),
            ],
        );
        // Starting CoreMediaIO on a cold iOS 26 USB device switches its USB configuration (4 -> 5),
        // briefly re-enumerating USB about 0.3 to 1.1 s later.
        (on_usb_mode_transition)(Duration::from_secs(5));
        let status = start_stream(device, stream);
        if status != 0 {
            callback_target.disarm();
            LOG.debug(
                "CMIODeviceStartStream failed",
                &[("device", LogValue::id(&inner.udid)), ("status", LogValue::public(status))],
            );
            return Err(IosDeviceMediaFailure::Unavailable("The USB screen capture stream did not start.".to_owned()));
        }
        Ok(Self {
            inner,
            device,
            stream,
            queue,
            drain_queue,
            on_usb_mode_transition,
            alive_listener: Mutex::new(listener),
            callback_target,
        })
    }

    fn remove_alive_listener(&self) {
        let listener = self.alive_listener.lock().unwrap_or_else(PoisonError::into_inner).take();
        drop(listener);
    }

    /// Waits briefly for the first video frame so a cold USB reconfiguration drop surfaces before
    /// the stream is announced to any client. Returns `false` when the Session's generation dropped
    /// during startup (the caller closes and retries on the new generation); returns `true` once a
    /// frame arrives or `timeout` (2 s is the usual one) elapses with the generation still alive.
    pub async fn wait_until_ready(&self, generation_alive: impl Fn() -> bool + Send + Sync, timeout: Duration) -> bool {
        if !generation_alive() {
            return false;
        }
        if self.inner.lock().has_received_frame {
            return true;
        }
        let mut first_frame = self.inner.first_frame.subscribe();
        let deadline = Instant::now() + timeout;
        loop {
            if !generation_alive() {
                return false;
            }
            if Instant::now() >= deadline {
                return true;
            }
            tokio::select! {
                // The sender lives in `self`, so the wait only ends by the value.
                _ = first_frame.wait_for(|arrived| *arrived) => {
                    return !self.inner.lock().closed && generation_alive();
                }
                () = tokio::time::sleep(Duration::from_millis(25)) => {}
            }
        }
    }
}

impl Drop for IosDeviceCmioScreenStream {
    fn drop(&mut self) {
        self.remove_alive_listener();
        self.callback_target.disarm();
    }
}

#[async_trait]
impl IosDeviceStream for IosDeviceCmioScreenStream {
    fn request_keyframe(&self) {
        let cached = {
            let state = self.inner.lock();
            if state.closed {
                return;
            }
            state.last_config.clone().zip(state.last_sync_unit.clone())
        };
        let Some((config, (data, rtp_timestamp))) = cached else { return };
        // A late subscriber (a recording attaching to an active mirror): replay the latest decoder
        // configuration and IDR at once, without waiting for the next group of pictures.
        let weak = Arc::downgrade(&self.inner);
        self.drain_queue.exec_async(move || {
            let Some(inner) = weak.upgrade() else { return };
            if inner.lock().closed {
                return;
            }
            (inner.events)(configuration_event(&config));
            (inner.events)(IosDeviceStreamEvent::AccessUnit { data, is_sync: true, rtp_timestamp });
        });
    }

    async fn close(&self) -> Result<(), IosDeviceMediaFailure> {
        if std::mem::replace(&mut self.inner.lock().closed, true) {
            return Ok(());
        }
        self.inner.first_frame.send_replace(true);

        self.remove_alive_listener();
        self.callback_target.disarm();

        // Stopping CoreMediaIO makes macOS revert the USB configuration (5 -> 4) about 15.5 s later,
        // briefly re-enumerating USB.
        (self.on_usb_mode_transition)(Duration::from_secs(20));
        let (device, stream) = (self.device, self.stream);
        let status = blocking(move || stop_stream(device, stream)).await?;
        if status != 0 {
            LOG.debug(
                "CMIODeviceStopStream returned non-zero status",
                &[("device", LogValue::id(&self.inner.udid)), ("status", LogValue::public(status))],
            );
        }

        // Drain what is still queued so no event fires after `close` returns.
        let (drained, finished) = oneshot::channel();
        let queue = self.queue.clone();
        self.drain_queue.exec_async(move || {
            while queue.dequeue().is_some() {}
            if drained.send(()).is_err() {
                LOG.debug("nobody waits for the CMIO queue drain any more", &[]);
            }
        });
        if finished.await.is_err() {
            LOG.debug("CMIO queue drain did not run", &[("device", LogValue::id(&self.inner.udid))]);
        }
        LOG.debug("CMIO raw H.264 stream closed", &[("device", LogValue::id(&self.inner.udid))]);
        Ok(())
    }
}

async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Result<T, IosDeviceMediaFailure> {
    tokio::task::spawn_blocking(work).await.map_err(|error| {
        LOG.debug("CMIO work did not finish", &[("error", LogValue::error(&error))]);
        IosDeviceMediaFailure::Other("The USB screen capture work did not finish.".to_owned())
    })
}

/// Reads Camera access when running inside an app bundle, so the app can explain why mirroring over
/// USB needs it before macOS shows the system prompt.
fn check_camera_authorization() -> Result<(), IosDeviceMediaFailure> {
    let bundled = match std::env::current_exe() {
        Ok(path) => path.components().any(|part| part.as_os_str().to_string_lossy().ends_with(".app")),
        Err(error) => {
            // Without the path the access is read anyway: better to refuse than to raise a prompt.
            LOG.debug("executable path could not be read", &[("error", LogValue::error(&error))]);
            true
        }
    };
    if !bundled {
        return Ok(());
    }
    camera_access(camera_authorization())
}

fn camera_access(authorization: CameraAuthorization) -> Result<(), IosDeviceMediaFailure> {
    match authorization {
        CameraAuthorization::Authorized => Ok(()),
        CameraAuthorization::Denied => Err(IosDeviceMediaFailure::CameraPermissionDenied(
            "Camera access is denied. Allow Camera access for Trail in System Settings.".to_owned(),
        )),
        CameraAuthorization::NotDetermined | CameraAuthorization::Unknown => {
            Err(IosDeviceMediaFailure::CameraPermissionRequired(format!(
                "Camera access is needed to mirror a device with iOS {} or earlier via USB.",
                PhysicalDeviceMirroring::LAST_CORE_MEDIA_IO_MAJOR_VERSION
            )))
        }
    }
}

fn enable_screen_capture_devices_if_needed() {
    if SCREEN_CAPTURE_ALLOWED.swap(true, Ordering::SeqCst) {
        return;
    }
    let status = allow_screen_capture_devices();
    if status != 0 {
        LOG.debug("CMIO AllowScreenCaptureDevices returned non-zero status", &[("status", LogValue::public(status))]);
    }
}

async fn discover_device_id(
    udid: &str,
    device_name: &str,
    timeout: Duration,
) -> Result<CmioObjectId, IosDeviceMediaFailure> {
    let deadline = Instant::now() + timeout;
    loop {
        let (wanted_udid, wanted_name) = (udid.to_owned(), device_name.to_owned());
        match blocking(move || match_device(&wanted_udid, &wanted_name, &capture_candidates())).await? {
            DeviceMatch::Found(id) => return Ok(id),
            DeviceMatch::Ambiguous(count) => {
                return Err(IosDeviceMediaFailure::Refused(format!(
                    "Multiple USB iOS devices ({count}) share the name '{device_name}'. Rename one device in \
                     Settings to mirror over USB."
                )));
            }
            DeviceMatch::NotFound => {
                if Instant::now() >= deadline {
                    return Err(IosDeviceMediaFailure::Unavailable(format!(
                        "The USB iOS device '{device_name}' did not appear as a screen capture source. Reconnect \
                         the cable and retry."
                    )));
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
}

struct Candidate {
    id: CmioObjectId,
    uid: String,
    name: String,
}

#[derive(Debug, PartialEq, Eq)]
enum DeviceMatch {
    Found(CmioObjectId),
    Ambiguous(usize),
    NotFound,
}

fn capture_candidates() -> Vec<Candidate> {
    device_ids()
        .into_iter()
        .filter(|id| string_property(*id, PROPERTY_MODEL_UID).as_deref() == Some("iOS Device"))
        .map(|id| Candidate {
            id,
            uid: string_property(id, PROPERTY_DEVICE_UID).unwrap_or_default(),
            name: string_property(id, PROPERTY_NAME).unwrap_or_default(),
        })
        .collect()
}

/// By UDID inside the capture device's UID first, then by a name only one device has.
fn match_device(udid: &str, device_name: &str, candidates: &[Candidate]) -> DeviceMatch {
    let normalize = |value: &str| value.to_lowercase().replace('-', "");
    let wanted = normalize(udid);
    let by_uid = candidates.iter().find(|candidate| {
        let uid = normalize(&candidate.uid);
        !uid.is_empty() && (uid.contains(&wanted) || wanted.contains(&uid))
    });
    if let Some(candidate) = by_uid {
        return DeviceMatch::Found(candidate.id);
    }
    let by_name: Vec<&Candidate> = candidates.iter().filter(|candidate| candidate.name == device_name).collect();
    match by_name.as_slice() {
        [only] => DeviceMatch::Found(only.id),
        [] => DeviceMatch::NotFound,
        several => DeviceMatch::Ambiguous(several.len()),
    }
}

fn first_input_stream_id(device: CmioObjectId) -> Result<CmioObjectId, IosDeviceMediaFailure> {
    let Some(streams) = input_stream_ids(device) else {
        return Err(IosDeviceMediaFailure::Unavailable(
            "The USB screen capture device exposes no video stream.".to_owned(),
        ));
    };
    streams.first().copied().ok_or_else(|| {
        IosDeviceMediaFailure::Unavailable("The USB screen capture device stream list could not be read.".to_owned())
    })
}
