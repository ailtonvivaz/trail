//! Host-side client of one booted simulator's CoreDevice features: displays, display updates,
//! motion capabilities, the hinge angle and the hinge/orientation controls. Needs no Device Hub.
//!
//! Reads hold one connection per service for the life of the client (a warm `displayinfo` costs
//! 1–4 ms; a fresh connection pays the guest's per-peer setup). Each stream owns a connection of
//! its own, cancelled when its consumer drops the stream.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_base::stream::{ThrowingEventStream, throwing_event_stream};
use trail_base::{Buffering, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::IosSimulatorToolchainResolver;
use trail_ios_toolchain::native::{IosSimulatorPrivateFrameworks, PlatformObject, pooled, resolve_simulator_device};
use uuid::Uuid;

use crate::channel::IosCoreDeviceChannel;
use crate::connection::IosCoreDeviceXpcConnection;
use crate::display_report::{IosCoreDeviceDisplayInfo, IosCoreDeviceDisplayReport};
use crate::motion::{
    IosCoreDeviceMotion, IosCoreDeviceMotionCapabilities, IosDeviceMotionStateSample, IosHingeAngleSample,
};
use crate::native::{XpcObject, system_uptime};
use crate::protocol::{IosCoreDeviceVersion, IosCoreDeviceWire};
use crate::screen_map::IosCoreDeviceScreenMap;
use crate::subscription::{Elements, IosCoreDeviceSubscription};
use crate::virtual_machine_control::{
    IosVirtualMachineControl, IosVirtualMachineControlTiming, IosVirtualMachineControlWriter,
};
use crate::xpc_dictionary::IosXpcDictionary;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosCoreDeviceClientTiming {
    pub request_timeout: Duration,
    /// Bounds only the wait for a stream's first push; the provider sends the current state first.
    pub first_push_timeout: Duration,
    pub stream_buffer_limit: usize,
}

impl Default for IosCoreDeviceClientTiming {
    fn default() -> Self {
        Self {
            request_timeout: Duration::from_secs(5),
            first_push_timeout: Duration::from_secs(5),
            stream_buffer_limit: 64,
        }
    }
}

/// Opens a connection to a service of the guest; it may block.
pub type IosCoreDeviceConnect = Arc<dyn Fn(&str) -> TrailResult<Arc<dyn IosCoreDeviceChannel>> + Send + Sync>;
pub type IosCoreDeviceReadVersion = Arc<dyn Fn() -> TrailResult<IosCoreDeviceVersion> + Send + Sync>;

pub struct IosCoreDeviceClient {
    device_identifier: String,
    /// The device type's display list; `None` only for clients built without one (tests).
    screen_map: Option<IosCoreDeviceScreenMap>,
    timing: IosCoreDeviceClientTiming,
    connect: IosCoreDeviceConnect,
    read_version: IosCoreDeviceReadVersion,
    version: Mutex<Option<IosCoreDeviceVersion>>,
    read_channels: Mutex<HashMap<&'static str, Arc<dyn IosCoreDeviceChannel>>>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn same(a: &Arc<dyn IosCoreDeviceChannel>, b: &Arc<dyn IosCoreDeviceChannel>) -> bool {
    std::ptr::addr_eq(Arc::as_ptr(a), Arc::as_ptr(b))
}

/// The display list of a `SimDeviceType`'s capabilities, as far as the screen map reads it.
fn declared_capabilities(capabilities: &PlatformObject) -> Option<plist::Value> {
    const TEXT: [&str; 2] = ["displayName", "displayType"];
    const NUMBERS: [&str; 5] = ["screenID", "width", "height", "scale", "nativeRotation"];
    let displays = capabilities.entry("capabilities")?.entry("displays")?.as_array()?;
    let displays = displays
        .iter()
        .map(|display| {
            if !display.is_dictionary() {
                return None;
            }
            let mut fields = plist::Dictionary::new();
            for key in TEXT {
                if let Some(text) = display.entry(key).and_then(|value| value.as_string()) {
                    fields.insert(key.to_owned(), text.into());
                }
            }
            for key in NUMBERS {
                if let Some(number) = display.entry(key).and_then(|value| value.as_f64()) {
                    fields.insert(key.to_owned(), number.into());
                }
            }
            Some(plist::Value::Dictionary(fields))
        })
        .collect::<Option<Vec<_>>>()?;
    let mut inner = plist::Dictionary::new();
    inner.insert("displays".to_owned(), plist::Value::Array(displays));
    let mut root = plist::Dictionary::new();
    root.insert("capabilities".to_owned(), plist::Value::Dictionary(inner));
    Some(plist::Value::Dictionary(root))
}

impl IosCoreDeviceClient {
    pub fn new(
        device_identifier: impl Into<String>,
        screen_map: Option<IosCoreDeviceScreenMap>,
        timing: IosCoreDeviceClientTiming,
        read_version: IosCoreDeviceReadVersion,
        connect: IosCoreDeviceConnect,
    ) -> Self {
        Self {
            device_identifier: device_identifier.into(),
            screen_map,
            timing,
            connect,
            read_version,
            version: Mutex::new(None),
            read_channels: Mutex::new(HashMap::new()),
        }
    }

    /// A client for the booted simulator `udid`, resolved through the in-process CoreSimulator of
    /// the active toolchain. The device type's display list supplies the `screenID` of each
    /// display. It blocks on CoreSimulator.
    pub fn live(udid: &str, timing: IosCoreDeviceClientTiming) -> TrailResult<Self> {
        let code = TrailErrorCode::CapabilityUnavailable;
        let frameworks = IosSimulatorPrivateFrameworks::load_active(false, &IosSimulatorToolchainResolver::default())
            .map_err(|error| error.trail_error(code))?;
        let (device, screen_map) = pooled(|| {
            let device = resolve_simulator_device(udid, &frameworks.toolchain, true, code)?;
            let capabilities = device
                .value("deviceType")
                .and_then(|device_type| device_type.value("capabilities"))
                .and_then(|capabilities| declared_capabilities(&capabilities));
            let screen_map = IosCoreDeviceScreenMap::from_capabilities(capabilities.as_ref())?;
            Ok::<_, TrailError>((device, screen_map))
        })?;
        Ok(Self::new(
            udid,
            Some(screen_map),
            timing,
            Arc::new(IosCoreDeviceVersion::installed),
            Arc::new(move |service| {
                let channel: Arc<dyn IosCoreDeviceChannel> =
                    Arc::new(IosCoreDeviceXpcConnection::connect(&device, service)?);
                Ok(channel)
            }),
        ))
    }

    pub fn screen_map(&self) -> Option<&IosCoreDeviceScreenMap> {
        self.screen_map.as_ref()
    }

    // Displays

    pub async fn display_report(&self) -> TrailResult<IosCoreDeviceDisplayReport> {
        let reply = self.read(IosCoreDeviceDisplayInfo::SERVICE, IosCoreDeviceDisplayInfo::ACTION).await?;
        IosCoreDeviceDisplayInfo::report_from_reply(&reply, self.screen_map.as_ref())
    }

    /// `displayinfoupdates`: the current report first, then a full report whenever a display
    /// changes (activity, backlight, rotation). Pushed by the guest, no polling.
    pub fn display_reports(&self) -> ThrowingEventStream<IosCoreDeviceDisplayReport, TrailError> {
        let screen_map = self.screen_map.clone();
        self.subscribe(
            IosCoreDeviceDisplayInfo::UPDATES_SERVICE,
            IosCoreDeviceDisplayInfo::UPDATES_ACTION,
            |side_channel| IosCoreDeviceWire::stream_input(side_channel, None),
            move |side_channel| {
                Box::new(move |event| {
                    IosCoreDeviceWire::pushed_elements(event, side_channel)?
                        .into_iter()
                        .enumerate()
                        .map(|(index, element)| {
                            IosCoreDeviceDisplayInfo::report(
                                &IosXpcDictionary::new(element, format!("event.elements[{index}]"))?,
                                screen_map.as_ref(),
                            )
                        })
                        .collect()
                })
            },
        )
    }

    // Motion

    pub async fn motion_capabilities(&self) -> TrailResult<IosCoreDeviceMotionCapabilities> {
        let reply = self.read(IosCoreDeviceMotion::SERVICE, IosCoreDeviceMotion::CAPABILITIES_ACTION).await?;
        IosCoreDeviceMotion::capabilities(&reply)
    }

    /// `streamhingeangle`: the provider's last known angle first, then every change of 0.1° at
    /// most every 100 ms. Callers check `motion_capabilities().hinge_angle` first; a device without
    /// a hinge refuses the stream.
    pub fn hinge_angles(&self) -> ThrowingEventStream<IosHingeAngleSample, TrailError> {
        self.subscribe(
            IosCoreDeviceMotion::SERVICE,
            IosCoreDeviceMotion::HINGE_STREAM_ACTION,
            IosCoreDeviceMotion::hinge_stream_input,
            |side_channel| {
                Box::new(move |event| IosCoreDeviceMotion::hinge_samples(event, side_channel, system_uptime()))
            },
        )
    }

    /// `streamdevicemotionstate`: the device's physical orientation, current state first, then
    /// every change. Callers check `motion_capabilities().device_motion_state` first.
    pub fn device_motion_states(&self) -> ThrowingEventStream<IosDeviceMotionStateSample, TrailError> {
        self.subscribe(
            IosCoreDeviceMotion::SERVICE,
            IosCoreDeviceMotion::MOTION_STATE_STREAM_ACTION,
            IosCoreDeviceMotion::motion_state_stream_input,
            |side_channel| Box::new(move |event| IosCoreDeviceMotion::motion_state_samples(event, side_channel)),
        )
    }

    // Controls

    /// A writer for the hinge and orientation controls, over its own connection into the same
    /// simulator.
    pub fn virtual_machine_control_writer(
        &self,
        timing: IosVirtualMachineControlTiming,
    ) -> IosVirtualMachineControlWriter {
        let connect = self.connect.clone();
        IosVirtualMachineControlWriter::new(timing, Arc::new(move || connect(IosVirtualMachineControl::SERVICE)))
    }

    pub fn close(&self) {
        let channels: Vec<_> = lock(&self.read_channels).drain().map(|(_, channel)| channel).collect();
        for channel in channels {
            channel.cancel();
        }
    }

    // Plumbing

    fn installed_version(&self) -> TrailResult<IosCoreDeviceVersion> {
        if let Some(cached) = lock(&self.version).clone() {
            return Ok(cached);
        }
        let read = (self.read_version)()?;
        *lock(&self.version) = Some(read.clone());
        Ok(read)
    }

    async fn read(&self, service: &'static str, action: &str) -> TrailResult<XpcObject> {
        let request = IosCoreDeviceWire::request(
            action,
            &self.device_identifier,
            &self.installed_version()?,
            None,
            Uuid::new_v4(),
        );
        let channel = self.read_channel(service)?;
        let reply = channel.request(request, self.timing.request_timeout).await;
        if reply.is_err() && channel.is_invalidated() {
            self.drop_read_channel(service, &channel);
        }
        reply
    }

    fn read_channel(&self, service: &'static str) -> TrailResult<Arc<dyn IosCoreDeviceChannel>> {
        if let Some(channel) = lock(&self.read_channels).get(service)
            && !channel.is_invalidated()
        {
            return Ok(channel.clone());
        }
        let channel = (self.connect)(service)?;
        let (kept, extra) = {
            let mut channels = lock(&self.read_channels);
            match channels.get(service) {
                Some(existing) if !existing.is_invalidated() => (existing.clone(), Some(channel)),
                _ => {
                    channels.insert(service, channel.clone());
                    (channel, None)
                }
            }
        };
        if let Some(extra) = extra {
            extra.cancel();
        }
        Ok(kept)
    }

    fn drop_read_channel(&self, service: &str, channel: &Arc<dyn IosCoreDeviceChannel>) {
        {
            let mut channels = lock(&self.read_channels);
            if channels.get(service).is_some_and(|current| same(current, channel)) {
                channels.remove(service);
            }
        }
        channel.cancel();
    }

    /// Must run inside a Tokio runtime, which bounds the wait for the first push.
    fn subscribe<T: Send + 'static>(
        &self,
        service: &'static str,
        action: &'static str,
        input: impl FnOnce(Uuid) -> XpcObject,
        elements: impl FnOnce(Uuid) -> Elements<T>,
    ) -> ThrowingEventStream<T, TrailError> {
        let (sender, stream) = throwing_event_stream(Buffering::Newest(self.timing.stream_buffer_limit.max(1)));
        let side_channel = Uuid::new_v4();
        let opened = self.installed_version().and_then(|version| {
            let request = IosCoreDeviceWire::request(
                action,
                &self.device_identifier,
                &version,
                Some(input(side_channel)),
                Uuid::new_v4(),
            );
            Ok((request, (self.connect)(service)?))
        });
        let (request, channel) = match opened {
            Ok(opened) => opened,
            Err(error) => {
                sender.fail(error);
                return stream;
            }
        };
        let cancelled = channel.clone();
        sender.on_termination(move |_| cancelled.cancel());
        let subscription =
            Arc::new(IosCoreDeviceSubscription::new(action, channel.clone(), sender, elements(side_channel)));
        let silent = Arc::downgrade(&subscription);
        channel.stream(&request, Arc::new(move |event| subscription.handle(event)));
        let timeout = self.timing.first_push_timeout;
        tokio::spawn(async move {
            tokio::time::sleep(timeout).await;
            if let Some(subscription) = silent.upgrade() {
                subscription.expire_if_silent();
            }
        });
        stream
    }
}
