//! A usbmuxd stand-in and the fakes of the adapter's dependencies.

use std::io::{Read, Write};
use std::net::Shutdown;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{Capabilities, SharedClock};
use trail_device::{DeviceLockState, DeviceTransport};
use trail_ios_device_contracts::{
    IosDeviceButtonUsage, IosDeviceDigitizerPhase, IosDeviceDisplayInfo, IosDeviceGeneration,
    IosDeviceGenerationEventHandler, IosDeviceGenerationFailure, IosDeviceGenerationInfo, IosDeviceGenerationOpening,
    IosDeviceInputEdge, IosDeviceInputFailure, IosDeviceMediaFailure, IosDeviceMediaStatus,
    IosDeviceOrientationRequest, IosDeviceOrientationState, IosDevicePanelPoint, IosDeviceScreenEdge, IosDeviceStream,
    IosDeviceStreamEventHandler, IosDeviceTouchPhase,
};
use trail_ios_device_link::{
    IosDevicePresenceMonitor, IosLockdownFailure, IosLockdownReading, IosLockdownValues, IosWirelessEnabling,
    IosWirelessSwitches, UsbMuxdClient,
};
use trail_runtime::DevicePhysicalOrientation;
use uuid::Uuid;

use crate::{IosDeviceAdapter, IosDeviceAdapterParts};

pub(super) const PHONE: &str = "00008150-001A2B3C4D5E6F70";

pub(super) fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

// usbmuxd

#[derive(Default)]
struct MuxState {
    devices: Vec<(i64, String)>,
    listeners: Vec<(u64, Arc<UnixStream>)>,
    connections: Vec<Arc<UnixStream>>,
    next_connection: u64,
    stopped: bool,
}

/// Answers `ListDevices`; for `Listen` replies, replays what is attached and pushes later events.
pub(super) struct FakeUsbMuxd {
    /// Under `/tmp`: a socket path is short.
    _directory: tempfile::TempDir,
    pub path: String,
    state: Arc<Mutex<MuxState>>,
}

fn message(message_type: &str, mux_id: i64) -> plist::Dictionary {
    let mut message = plist::Dictionary::new();
    message.insert("MessageType".to_owned(), message_type.into());
    message.insert("DeviceID".to_owned(), plist::Value::Integer(mux_id.into()));
    message
}

fn attached(mux_id: i64, udid: &str) -> plist::Dictionary {
    let mut properties = plist::Dictionary::new();
    properties.insert("DeviceID".to_owned(), plist::Value::Integer(mux_id.into()));
    properties.insert("SerialNumber".to_owned(), udid.into());
    properties.insert("ConnectionType".to_owned(), "USB".into());
    properties.insert("ProductID".to_owned(), plist::Value::Integer(4776.into()));
    let mut attached = message("Attached", mux_id);
    attached.insert("Properties".to_owned(), plist::Value::Dictionary(properties));
    attached
}

fn result(number: i64) -> plist::Dictionary {
    let mut result = plist::Dictionary::new();
    result.insert("MessageType".to_owned(), "Result".into());
    result.insert("Number".to_owned(), plist::Value::Integer(number.into()));
    result
}

/// The usbmuxd framing: length, version 1, plist message 8 and the tag, little endian.
fn send(message: plist::Dictionary, mut connection: &UnixStream) {
    let mut body = Vec::new();
    plist::to_writer_xml(&mut body, &plist::Value::Dictionary(message)).unwrap();
    let mut data = Vec::new();
    for word in [u32::try_from(body.len() + 16).unwrap(), 1, 8, 1] {
        data.extend_from_slice(&word.to_le_bytes());
    }
    data.extend(body);
    // A client that left is noticed by its reader.
    let _ = connection.write_all(&data);
}

fn read_request(mut connection: &UnixStream) -> Option<plist::Dictionary> {
    let mut header = [0; 16];
    connection.read_exact(&mut header).ok()?;
    let length = u32::from_le_bytes([header[0], header[1], header[2], header[3]]) as usize;
    let mut body = vec![0; length.checked_sub(16)?];
    connection.read_exact(&mut body).ok()?;
    plist::from_bytes(&body).ok()
}

fn serve(state: &Mutex<MuxState>, id: u64, connection: &Arc<UnixStream>) {
    while let Some(request) = read_request(connection) {
        match request.get("MessageType").and_then(plist::Value::as_string) {
            Some("ListDevices") => {
                let list = locked(state)
                    .devices
                    .iter()
                    .map(|(mux_id, udid)| plist::Value::Dictionary(attached(*mux_id, udid)))
                    .collect();
                let mut reply = plist::Dictionary::new();
                reply.insert("DeviceList".to_owned(), plist::Value::Array(list));
                send(reply, connection);
            }
            Some("Listen") => {
                // Under the lock, so no event slips between the replay and the listen.
                let mut state = locked(state);
                send(result(0), connection);
                for (mux_id, udid) in &state.devices {
                    send(attached(*mux_id, udid), connection);
                }
                state.listeners.push((id, connection.clone()));
            }
            _ => send(result(1), connection),
        }
    }
    locked(state).listeners.retain(|(other, _)| *other != id);
}

impl FakeUsbMuxd {
    pub fn new(devices: &[(i64, &str)]) -> Self {
        let directory = tempfile::Builder::new().prefix("tm-").tempdir_in("/tmp").unwrap();
        let path = directory.path().join("mux").to_str().unwrap().to_owned();
        let listener = UnixListener::bind(&path).unwrap();
        let devices = devices.iter().map(|(id, udid)| (*id, (*udid).to_owned())).collect();
        let state = Arc::new(Mutex::new(MuxState { devices, ..MuxState::default() }));
        let shared = state.clone();
        std::thread::spawn(move || {
            for connection in listener.incoming() {
                let Ok(connection) = connection else { return };
                let connection = Arc::new(connection);
                let id = {
                    let mut state = locked(&shared);
                    if state.stopped {
                        return;
                    }
                    state.next_connection += 1;
                    state.connections.push(connection.clone());
                    state.next_connection
                };
                let shared = shared.clone();
                std::thread::spawn(move || serve(&shared, id, &connection));
            }
        });
        Self { _directory: directory, path, state }
    }

    pub fn listener_count(&self) -> usize {
        locked(&self.state).listeners.len()
    }

    pub fn attach(&self, mux_id: i64, udid: &str) {
        let mut state = locked(&self.state);
        state.devices.push((mux_id, udid.to_owned()));
        for (_, listener) in &state.listeners {
            send(attached(mux_id, udid), listener);
        }
    }

    pub fn detach(&self, mux_id: i64) {
        let mut state = locked(&self.state);
        state.devices.retain(|(other, _)| *other != mux_id);
        for (_, listener) in &state.listeners {
            send(message("Detached", mux_id), listener);
        }
    }

    pub fn pair(&self, mux_id: i64) {
        for (_, listener) in &locked(&self.state).listeners {
            send(message("Paired", mux_id), listener);
        }
    }

    pub fn monitor(&self) -> Arc<IosDevicePresenceMonitor> {
        Arc::new(IosDevicePresenceMonitor::new(
            UsbMuxdClient::new(self.path.clone()),
            Duration::from_millis(20),
            IosDevicePresenceMonitor::DEFAULT_USB_REENUMERATION_GRACE,
            None,
            Arc::default(),
        ))
    }
}

impl Drop for FakeUsbMuxd {
    fn drop(&mut self) {
        let connections = {
            let mut state = locked(&self.state);
            state.stopped = true;
            std::mem::take(&mut state.connections)
        };
        for connection in connections {
            // A client may have closed already.
            let _ = connection.shutdown(Shutdown::Both);
        }
        // Wakes the accept loop so it sees the stop.
        let _ = UnixStream::connect(&self.path);
    }
}

pub(super) fn adapter(
    server: &FakeUsbMuxd,
    lockdown: Arc<dyn IosLockdownReading>,
    clock: SharedClock,
    configure: impl FnOnce(&mut IosDeviceAdapterParts),
) -> Arc<IosDeviceAdapter> {
    let mut parts = IosDeviceAdapterParts::new(lockdown, Arc::new(FakeGenerationOpener));
    parts.presence = server.monitor();
    parts.clock = clock;
    configure(&mut parts);
    IosDeviceAdapter::new(parts)
}

// Lockdown

pub(super) fn ready_values() -> IosLockdownValues {
    IosLockdownValues {
        device_name: Some("Test iPhone".into()),
        product_type: Some("iPhone18,1".into()),
        product_version: Some("27.0".into()),
        password_protected: Some(true),
        developer_mode_enabled: Some(true),
        ..IosLockdownValues::default()
    }
}

pub(super) struct FakeLockdown {
    state: Mutex<(Result<IosLockdownValues, IosLockdownFailure>, usize)>,
}

impl FakeLockdown {
    pub fn new(result: Result<IosLockdownValues, IosLockdownFailure>) -> Arc<Self> {
        Arc::new(Self { state: Mutex::new((result, 0)) })
    }

    pub fn reads(&self) -> usize {
        locked(&self.state).1
    }

    pub fn answer(&self, result: Result<IosLockdownValues, IosLockdownFailure>) {
        locked(&self.state).0 = result;
    }
}

#[async_trait]
impl IosLockdownReading for FakeLockdown {
    async fn read_values(
        &self,
        _udid: &str,
        _transport: DeviceTransport,
    ) -> Result<IosLockdownValues, IosLockdownFailure> {
        let mut state = locked(&self.state);
        state.1 += 1;
        state.0.clone()
    }
}

#[derive(Default)]
pub(super) struct Switches {
    state: Mutex<(Vec<String>, Option<IosLockdownFailure>)>,
}

impl Switches {
    pub fn calls(&self) -> Vec<String> {
        locked(&self.state).0.clone()
    }

    pub fn fail_with(&self, failure: Option<IosLockdownFailure>) {
        locked(&self.state).1 = failure;
    }
}

#[async_trait]
impl IosWirelessEnabling for Switches {
    async fn enable_wireless(
        &self,
        udid: &str,
        _transport: DeviceTransport,
    ) -> Result<IosWirelessSwitches, IosLockdownFailure> {
        let mut state = locked(&self.state);
        state.0.push(udid.to_owned());
        match &state.1 {
            Some(failure) => Err(failure.clone()),
            None => Ok(IosWirelessSwitches { enabled: vec!["EnableWifiConnections".into()] }),
        }
    }
}

// Generations

pub(super) struct FakeGenerationOpener;

#[async_trait]
impl IosDeviceGenerationOpening for FakeGenerationOpener {
    async fn open(
        &self,
        _udid: &str,
        _transport: DeviceTransport,
        _events: IosDeviceGenerationEventHandler,
    ) -> Result<Arc<dyn IosDeviceGeneration>, IosDeviceGenerationFailure> {
        Err(IosDeviceGenerationFailure::Unavailable("no tunnel in this test".into()))
    }
}

/// An unlocked iPhone held upright; it streams nothing and takes no input.
pub(super) struct FakeGeneration {
    info: IosDeviceGenerationInfo,
}

impl FakeGeneration {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            info: IosDeviceGenerationInfo {
                transport: DeviceTransport::Usb,
                rsd_port: 58783,
                services: Vec::new(),
                lock_state: Some(DeviceLockState::Unlocked),
            },
        })
    }
}

fn unused_media() -> IosDeviceMediaFailure {
    IosDeviceMediaFailure::Other("not used by these tests".into())
}

fn unused_input() -> IosDeviceInputFailure {
    IosDeviceInputFailure::Unavailable("not used by these tests".into())
}

impl Capabilities for FakeGeneration {}

#[async_trait]
impl IosDeviceGeneration for FakeGeneration {
    fn info(&self) -> &IosDeviceGenerationInfo {
        &self.info
    }

    async fn ping(&self) -> Result<(), IosDeviceGenerationFailure> {
        Ok(())
    }

    fn lock_state(&self) -> Option<DeviceLockState> {
        self.info.lock_state
    }

    fn is_alive(&self) -> bool {
        true
    }

    async fn media_status(&self) -> Result<IosDeviceMediaStatus, IosDeviceMediaFailure> {
        Err(unused_media())
    }

    async fn open_stream(
        &self,
        _client_session_id: Uuid,
        _timeout: Duration,
        _events: IosDeviceStreamEventHandler,
    ) -> Result<Arc<dyn IosDeviceStream>, IosDeviceMediaFailure> {
        Err(unused_media())
    }

    async fn stop_media_session(&self, _client_session_id: Uuid) -> Result<(), IosDeviceMediaFailure> {
        Ok(())
    }

    async fn display_info(&self) -> Result<IosDeviceDisplayInfo, IosDeviceGenerationFailure> {
        Ok(IosDeviceDisplayInfo {
            width_pixels: Some(1206),
            height_pixels: Some(2622),
            scale: Some(3.0),
            issues: Vec::new(),
        })
    }

    async fn capture_screenshot_png(&self) -> Result<Vec<u8>, IosDeviceMediaFailure> {
        Err(unused_media())
    }

    async fn touch(
        &self,
        _phase: IosDeviceTouchPhase,
        _point: IosDevicePanelPoint,
    ) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn digitizer(
        &self,
        _phase: IosDeviceDigitizerPhase,
        _point: IosDevicePanelPoint,
        _edge: IosDeviceScreenEdge,
    ) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn button(
        &self,
        _button: IosDeviceButtonUsage,
        _edge: IosDeviceInputEdge,
    ) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn key(&self, _usage: u16, _edge: IosDeviceInputEdge) -> Result<(), IosDeviceInputFailure> {
        Err(unused_input())
    }

    async fn orientation(
        &self,
        _request: IosDeviceOrientationRequest,
    ) -> Result<IosDeviceOrientationState, IosDeviceInputFailure> {
        Ok(IosDeviceOrientationState {
            orientation: DevicePhysicalOrientation::Portrait,
            non_flat_orientation: DevicePhysicalOrientation::Portrait,
            locked: false,
        })
    }

    async fn close(&self) {}
}
