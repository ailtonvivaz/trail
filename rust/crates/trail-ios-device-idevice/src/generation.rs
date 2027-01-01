//! One generation over the library: idevice brings up CoreDeviceProxy, the userspace tunnel and RSD.

use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest};
use trail_device::{DeviceLockState, DeviceTransport};
use trail_ios_device_contracts::{
    IosCoreDeviceInvoking, IosDeviceButtonUsage, IosDeviceClipboardServices, IosDeviceConfigurationServices,
    IosDeviceDigitizerPhase, IosDeviceDisplayInfo, IosDeviceGeneration, IosDeviceGenerationEventHandler,
    IosDeviceGenerationFailure, IosDeviceGenerationInfo, IosDeviceGenerationJson, IosDeviceGenerationOpening,
    IosDeviceInputEdge, IosDeviceInputFailure, IosDeviceLocationServices, IosDeviceLogServices, IosDeviceMediaFailure,
    IosDeviceMediaStatus, IosDeviceOrientationRequest, IosDeviceOrientationState, IosDevicePanelPoint,
    IosDevicePerformanceServices, IosDeviceRegionalServices, IosDeviceRemoteAxOpening, IosDeviceScreenEdge,
    IosDeviceServices, IosDeviceStream, IosDeviceStreamEventHandler, IosDeviceTouchContact, IosDeviceTouchPhase,
    IosHttpArchiveService,
};
use trail_logging::LogValue;
use uuid::Uuid;

use crate::TrailIdeviceLibrary;
use crate::native::{self, GenerationHandler, NativeGeneration, TouchContact};
use crate::serial::{SerialQueue, blocking};
use crate::services::is_failed_ack;
use crate::stream::IdeviceStream;

/// Opens generations through the library.
#[derive(Debug, Clone, Copy, Default)]
pub struct IdeviceGenerationOpener;

#[async_trait]
impl IosDeviceGenerationOpening for IdeviceGenerationOpener {
    async fn open(
        &self,
        udid: &str,
        transport: DeviceTransport,
        events: IosDeviceGenerationEventHandler,
    ) -> Result<Arc<dyn IosDeviceGeneration>, IosDeviceGenerationFailure> {
        if !TrailIdeviceLibrary::is_compatible() {
            return Err(IosDeviceGenerationFailure::Other(
                "The physical device library has an unexpected version.".into(),
            ));
        }
        let handler: GenerationHandler = Box::new(move |code, detail| {
            if let Some(event) = IosDeviceGenerationJson::event(code, detail.as_deref()) {
                events(event);
            }
        });
        let udid = udid.to_owned();
        let code = TrailIdeviceLibrary::transport_code(transport);
        // The library call blocks (bounded to 15 s by the library).
        let target = udid.clone();
        let (native, json) = blocking(move || NativeGeneration::open(&target, code, handler)).await;
        let decoded = match json {
            Some(json) => IosDeviceGenerationJson::decode_open(&json),
            None => Err(IosDeviceGenerationFailure::Other("The physical device library returned nothing.".into())),
        };
        let info = match decoded {
            Ok(info) => info,
            Err(failure) => {
                if let Some(native) = native {
                    blocking(move || native.close(is_failed_ack)).await;
                }
                return Err(failure);
            }
        };
        let Some(native) = native else {
            return Err(IosDeviceGenerationFailure::Other("The session opened without a handle.".into()));
        };
        Ok(Arc::new(IdeviceGeneration {
            native: Arc::new(native),
            owner: tokio::runtime::Handle::current(),
            info,
            udid,
            display: Mutex::new(None),
            queue: SerialQueue::default(),
        }))
    }
}

/// An open generation. Input, media and close take turns; the device tools run beside them, so a pull that takes
/// seconds never holds up a touch. `close` waits for both before the handle is freed.
pub struct IdeviceGeneration {
    pub(crate) native: Arc<NativeGeneration>,
    pub(crate) owner: tokio::runtime::Handle,
    pub(crate) info: IosDeviceGenerationInfo,
    pub(crate) udid: String,
    /// The screen size, read once per generation.
    display: Mutex<Option<IosDeviceDisplayInfo>>,
    queue: SerialQueue,
}

impl IdeviceGeneration {
    /// A library call in this generation's turn; `None` once closed or when it returned nothing.
    async fn on_queue(
        &self,
        body: impl FnOnce(&NativeGeneration) -> Option<Vec<u8>> + Send + 'static,
    ) -> Option<Vec<u8>> {
        let native = self.native.clone();
        self.queue.run(move || body(&native)).await
    }

    /// One HID send: the answer is its acknowledgement.
    async fn input(
        &self,
        body: impl FnOnce(&NativeGeneration) -> Option<Vec<u8>> + Send + 'static,
    ) -> Result<(), IosDeviceInputFailure> {
        self.contact(body).await.map(|_| ())
    }

    /// Include the time between the blocking call returning and the async caller resuming.
    async fn contact(
        &self,
        body: impl FnOnce(&NativeGeneration) -> Option<Vec<u8>> + Send + 'static,
    ) -> Result<Duration, IosDeviceInputFailure> {
        let native = self.native.clone();
        let (json, returned) = self.queue.run(move || (body(&native), Instant::now())).await;
        let elapsed = IosDeviceGenerationJson::decode_touch_ack(&json.ok_or_else(input_closed)?)?;
        Ok(elapsed.saturating_add(returned.elapsed()))
    }
}

fn input_closed() -> IosDeviceInputFailure {
    IosDeviceInputFailure::TunnelLost("The physical device session is closed.".into())
}

fn media_closed() -> IosDeviceMediaFailure {
    IosDeviceMediaFailure::TunnelLost("The physical device session is closed.".into())
}

fn media_silent() -> IosDeviceMediaFailure {
    IosDeviceMediaFailure::Other("The physical device library returned nothing.".into())
}

impl Capabilities for IdeviceGeneration {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn IosDeviceServices>(|| self.clone())
            .offer::<dyn IosCoreDeviceInvoking>(|| self.clone())
            .offer::<dyn IosDeviceLogServices>(|| self.clone())
            .offer::<dyn IosDeviceLocationServices>(|| self.clone())
            .offer::<dyn IosDeviceClipboardServices>(|| self.clone())
            .offer::<dyn IosDeviceConfigurationServices>(|| self.clone())
            .offer::<dyn IosDevicePerformanceServices>(|| self.clone())
            .offer::<dyn IosHttpArchiveService>(|| self.clone())
            .offer::<dyn IosDeviceRegionalServices>(|| self.clone())
            .offer::<dyn IosDeviceRemoteAxOpening>(|| self.clone());
    }
}

#[async_trait]
impl IosDeviceGeneration for IdeviceGeneration {
    fn info(&self) -> &IosDeviceGenerationInfo {
        &self.info
    }

    async fn ping(&self) -> Result<(), IosDeviceGenerationFailure> {
        let json = self
            .on_queue(NativeGeneration::ping)
            .await
            .ok_or_else(|| IosDeviceGenerationFailure::Unavailable("The physical device session is closed.".into()))?;
        IosDeviceGenerationJson::decode_ping(&json).map(|_| ())
    }

    fn lock_state(&self) -> Option<DeviceLockState> {
        self.native.lock_state().and_then(IosDeviceGenerationJson::lock_state)
    }

    fn is_alive(&self) -> bool {
        self.native.is_alive()
    }

    async fn media_status(&self) -> Result<IosDeviceMediaStatus, IosDeviceMediaFailure> {
        let json = self.on_queue(NativeGeneration::media_status).await.ok_or_else(media_closed)?;
        IosDeviceGenerationJson::decode_media_status(&json)
    }

    async fn open_stream(
        &self,
        client_session_id: Uuid,
        timeout: Duration,
        events: IosDeviceStreamEventHandler,
    ) -> Result<Arc<dyn IosDeviceStream>, IosDeviceMediaFailure> {
        let session = client_session_id.to_string();
        let seconds = timeout.as_secs().max(1);
        let handler = IdeviceStream::handler(events);
        let native = self.native.clone();
        let target = session.clone();
        // The library call blocks (bounded by the library); the turn keeps it apart from `close`, which joins the
        // generation thread.
        let opened = self.queue.run(move || native.open_stream(&target, seconds, handler)).await;
        let (stream, json) = opened.ok_or_else(media_closed)?;
        let stream = stream.map(|stream| IdeviceStream::new(stream, self.queue.clone()));
        let decoded = match json {
            Some(json) => IosDeviceGenerationJson::decode_stream_open(&json),
            None => Err(media_silent()),
        };
        match decoded {
            Ok(info) => crate::GENERATION_LOG.debug(
                "physical device stream opened",
                &[("payloadType", LogValue::public(info.payload_type.unwrap_or(-1)))],
            ),
            Err(failure) => {
                // Opened but unreadable: stop it rather than leave a session holding the microphone.
                if let Some(stream) = stream
                    && let Err(error) = stream.close().await
                {
                    // The orphan marker of the mirror still names it; it ends by its timeout.
                    crate::GENERATION_LOG.debug(
                        "an unreadable stream open could not be stopped",
                        &[
                            ("device", LogValue::id(&self.udid)),
                            ("session", LogValue::id(&session)),
                            ("error.type", LogValue::error_type(&error)),
                            ("error", LogValue::error(&error)),
                        ],
                    );
                }
                return Err(failure);
            }
        }
        match stream {
            Some(stream) => Ok(Arc::new(stream)),
            None => Err(IosDeviceMediaFailure::Other("The stream opened without a handle.".into())),
        }
    }

    async fn stop_media_session(&self, client_session_id: Uuid) -> Result<(), IosDeviceMediaFailure> {
        let session = client_session_id.to_string();
        let json = self.on_queue(move |native| native.stop_media_session(&session)).await.ok_or_else(media_closed)?;
        IosDeviceGenerationJson::decode_media_ack(&json)
    }

    async fn display_info(&self) -> Result<IosDeviceDisplayInfo, IosDeviceGenerationFailure> {
        if let Some(cached) = self.display.lock().unwrap_or_else(PoisonError::into_inner).clone() {
            return Ok(cached);
        }
        let udid = self.udid.clone();
        let transport = TrailIdeviceLibrary::transport_code(self.info.transport);
        // A lockdown read over the generation's transport: it does not touch the handle, so it takes no turn.
        let json = blocking(move || native::lockdown_display_json(&udid, transport))
            .await
            .ok_or_else(|| IosDeviceGenerationFailure::Other("The physical device library returned nothing.".into()))?;
        let info = IosDeviceGenerationJson::decode_display(&json)?;
        *self.display.lock().unwrap_or_else(PoisonError::into_inner) = Some(info.clone());
        Ok(info)
    }

    async fn capture_screenshot_png(&self) -> Result<Vec<u8>, IosDeviceMediaFailure> {
        // The capture takes 0.1 to 1 s (more for a large PNG over Wi-Fi). It takes no turn, so it never holds a
        // touch; `close` waits for it. The library serves captures one at a time.
        let native = self.native.clone();
        let (png, json) = blocking(move || native.screenshot()).await.ok_or_else(media_closed)?;
        let json = json.ok_or_else(media_silent)?;
        IosDeviceGenerationJson::decode_media_ack(&json)?;
        png.filter(|png| !png.is_empty())
            .ok_or_else(|| IosDeviceMediaFailure::Other("The screenshot reply carried no image.".into()))
    }

    async fn touch(
        &self,
        phase: IosDeviceTouchPhase,
        point: IosDevicePanelPoint,
    ) -> Result<Duration, IosDeviceInputFailure> {
        // The send is bounded to 2 s by the library.
        self.contact(move |native| native.touch(phase as i32, point.x, point.y)).await
    }

    async fn send_touch_contacts(&self, contacts: &[IosDeviceTouchContact]) -> Result<(), IosDeviceInputFailure> {
        let contacts: Vec<TouchContact> = contacts
            .iter()
            .map(|contact| TouchContact {
                id: contact.id,
                touching: contact.touching,
                x: contact.point.x,
                y: contact.point.y,
            })
            .collect();
        // The send is bounded to 2 s by the library.
        self.input(move |native| native.multitouch(&contacts)).await
    }

    async fn digitizer(
        &self,
        phase: IosDeviceDigitizerPhase,
        point: IosDevicePanelPoint,
        edge: IosDeviceScreenEdge,
    ) -> Result<Duration, IosDeviceInputFailure> {
        self.contact(move |native| native.edge(phase as i32, point.x, point.y, edge as i32)).await
    }

    async fn button(
        &self,
        button: IosDeviceButtonUsage,
        edge: IosDeviceInputEdge,
    ) -> Result<(), IosDeviceInputFailure> {
        self.input(move |native| native.button(button.page, button.usage, edge as i32)).await
    }

    async fn key(&self, usage: u16, edge: IosDeviceInputEdge) -> Result<(), IosDeviceInputFailure> {
        self.input(move |native| native.key(usage, edge as i32)).await
    }

    async fn key_chord(&self, usages: &[u16]) -> Result<(), IosDeviceInputFailure> {
        let usages = usages.to_vec();
        // The send is bounded to 5 s by the library.
        self.input(move |native| native.key_chord(&usages)).await
    }

    async fn orientation(
        &self,
        request: IosDeviceOrientationRequest,
    ) -> Result<IosDeviceOrientationState, IosDeviceInputFailure> {
        let json = self.on_queue(move |native| native.orientation(request as i32)).await.ok_or_else(input_closed)?;
        IosDeviceGenerationJson::decode_orientation(&json)
    }

    async fn close(&self) {
        let native = self.native.clone();
        self.queue.run(move || native.close(is_failed_ack)).await;
    }
}
