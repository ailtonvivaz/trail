use std::fmt;
use std::net::Ipv6Addr;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{
    Buffering, ThrowingEventSender, ThrowingEventStream, TrailError, TrailErrorCode, TrailResult, throwing_event_stream,
};
use trail_device::DeviceTransport;
use trail_ios_device_contracts::IosDeviceUdid;
use trail_logging::{Area, LogValue, Logger};

use crate::usbmuxd_socket::UsbMuxdSocket;
use crate::usbmuxd_wire;

pub(crate) static LOG_USBMUXD: Logger = Logger::new(Area::Ios, "usbmuxd");

const PROG_NAME: &str = "trail";

/// One device as usbmuxd reports it. A phone reachable over USB and Wi-Fi is two entries (two mux
/// ids) with one serial number; `IosDeviceRegistry` merges them.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct UsbMuxdDevice {
    pub mux_id: i64,
    /// The hardware UDID (usbmuxd's `SerialNumber`).
    pub udid: String,
    pub transport: DeviceTransport,
    /// The device's IP address on the network entry (`Properties.NetworkAddress`); `None` for USB
    /// entries and when usbmuxd gives none or one this client cannot read.
    pub network_address: Option<String>,
}

impl UsbMuxdDevice {
    pub fn new(mux_id: i64, udid: impl Into<String>, transport: DeviceTransport) -> Self {
        Self { mux_id, udid: udid.into(), transport, network_address: None }
    }
}

/// A pair record as usbmuxd stores it. `data` is the raw plist (handed to the device library as
/// is); it holds the host private key, so it is never logged.
#[derive(Clone, PartialEq, Eq)]
pub struct IosPairRecord {
    pub data: Vec<u8>,
    pub host_id: String,
}

impl IosPairRecord {
    pub fn new(data: Vec<u8>, host_id: impl Into<String>) -> Self {
        Self { data, host_id: host_id.into() }
    }
}

impl fmt::Debug for IosPairRecord {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("IosPairRecord(<redacted>)")
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum UsbMuxdEvent {
    Attached(UsbMuxdDevice),
    Detached {
        mux_id: i64,
    },
    /// usbmuxd saved a pairing record for the device: the user tapped Trust and the host finished
    /// pairing.
    Paired {
        mux_id: i64,
    },
}

/// Where the network discovery reads this Mac's pair record of a phone (the `HostID` for the
/// `authTag` match and the bytes the device library connects with).
#[async_trait]
pub trait IosPairRecordReading: Send + Sync {
    async fn read_pair_record(&self, udid: &str) -> TrailResult<Option<IosPairRecord>>;
}

/// Where the distributions install it.
const USBMUXD_PROGRAMS: [&str; 2] = ["/usr/sbin/usbmuxd", "/usr/bin/usbmuxd"];

/// Client of `/var/run/usbmuxd` (plist protocol): a `ListDevices` snapshot and a `Listen` event
/// stream. No lockdown and no TLS here, so presence stays cheap.
#[derive(Debug, Clone)]
pub struct UsbMuxdClient {
    socket_path: String,
    request_timeout: Duration,
    runs_only_with_devices: bool,
}

impl Default for UsbMuxdClient {
    /// The system's usbmuxd. On Linux the first cable starts it and the last one ends it.
    fn default() -> Self {
        Self::new(Self::DEFAULT_SOCKET_PATH).runs_only_with_devices(cfg!(target_os = "linux"))
    }
}

impl UsbMuxdClient {
    pub const DEFAULT_SOCKET_PATH: &'static str = "/var/run/usbmuxd";
    pub const DEFAULT_REQUEST_TIMEOUT: Duration = Duration::from_secs(5);

    pub fn new(socket_path: impl Into<String>) -> Self {
        Self {
            socket_path: socket_path.into(),
            request_timeout: Self::DEFAULT_REQUEST_TIMEOUT,
            runs_only_with_devices: false,
        }
    }

    #[must_use]
    pub fn request_timeout(mut self, timeout: Duration) -> Self {
        self.request_timeout = timeout;
        self
    }

    /// Whether usbmuxd is up only while a device is on a cable: then its absence means no device.
    #[must_use]
    pub fn runs_only_with_devices(mut self, only_with_devices: bool) -> Self {
        self.runs_only_with_devices = only_with_devices;
        self
    }

    /// Fails when usbmuxd does not answer; when it may be off for lack of a device, only when it is
    /// not installed either.
    pub async fn probe(&self) -> TrailResult<usize> {
        if self.is_off_without_devices() && !USBMUXD_PROGRAMS.iter().any(|path| std::path::Path::new(path).exists()) {
            return Err(unavailable("usbmuxd is not installed."));
        }
        Ok(self.list_devices().await?.len())
    }

    fn is_off_without_devices(&self) -> bool {
        self.runs_only_with_devices && !UsbMuxdSocket::is_served(&self.socket_path)
    }

    /// The devices attached right now.
    pub async fn list_devices(&self) -> TrailResult<Vec<UsbMuxdDevice>> {
        if self.is_off_without_devices() {
            return Ok(Vec::new());
        }
        self.request_reply(request("ListDevices"), |reply| {
            let list = reply
                .get("DeviceList")
                .and_then(plist::Value::as_array)
                .and_then(|list| list.iter().map(plist::Value::as_dictionary).collect::<Option<Vec<_>>>())
                .ok_or_else(|| unavailable("usbmuxd answered ListDevices without a device list."))?;
            Ok(list.into_iter().filter_map(device).collect())
        })
        .await
    }

    /// This Mac's pair record for `udid`, read with `ReadPairRecord`. Answers even when usbmuxd does
    /// not list the phone. `None` when usbmuxd has no record for that UDID. The record holds the host
    /// private key: its bytes are never logged.
    pub async fn read_pair_record(&self, udid: &str) -> TrailResult<Option<IosPairRecord>> {
        let mut message = request("ReadPairRecord");
        message.insert("PairRecordID".to_owned(), udid.into());
        self.request_reply(message, |reply| {
            let Some(data) = reply.get("PairRecordData").and_then(plist::Value::as_data) else {
                // usbmuxd answers a missing record with a Result carrying a non-zero Number.
                if reply.get("Number").and_then(plist::Value::as_signed_integer).is_some() {
                    return Ok(None);
                }
                return Err(unavailable("usbmuxd answered ReadPairRecord without a record or a result."));
            };
            let host_id = usbmuxd_wire::decode_body(data)
                .ok()
                .and_then(|record| record.get("HostID").and_then(plist::Value::as_string).map(str::to_owned))
                .filter(|host_id| !host_id.is_empty())
                .ok_or_else(|| unavailable("usbmuxd returned a pair record without a HostID."))?;
            Ok(Some(IosPairRecord::new(data.to_vec(), host_id)))
        })
        .await
    }

    /// Attach, detach and pairing events, starting with an `Attached` per device already present.
    /// Ends with an error when usbmuxd goes away (or refuses to listen); dropping the stream closes
    /// the connection. When this returns, usbmuxd already counts the client as listening.
    pub async fn listen(&self) -> ThrowingEventStream<UsbMuxdEvent, TrailError> {
        let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
        let path = self.socket_path.clone();
        let opened = tokio::task::spawn_blocking(move || open_listener(&path)).await;
        match opened {
            Ok(Ok(socket)) => start_reader(Arc::new(socket), sender),
            Ok(Err(error)) => sender.fail(error),
            Err(error) => {
                LOG_USBMUXD.debug("usbmuxd Listen ended early", &[("error", LogValue::error(&error))]);
                sender.fail(unavailable("The usbmuxd connection could not be opened."));
            }
        }
        stream
    }

    async fn request_reply<T: Send + 'static>(
        &self,
        message: plist::Dictionary,
        read: impl FnOnce(plist::Dictionary) -> TrailResult<T> + Send + 'static,
    ) -> TrailResult<T> {
        let (path, timeout) = (self.socket_path.clone(), self.request_timeout);
        let work = tokio::task::spawn_blocking(move || {
            let socket = UsbMuxdSocket::connect(&path, Some(timeout))?;
            socket.send(&usbmuxd_wire::encode(message, 1)?)?;
            read(read_message(&socket)?)
        });
        work.await.map_err(|error| {
            LOG_USBMUXD.debug("usbmuxd request ended early", &[("error", LogValue::error(&error))]);
            unavailable("The usbmuxd request ended early.")
        })?
    }
}

#[async_trait]
impl IosPairRecordReading for UsbMuxdClient {
    async fn read_pair_record(&self, udid: &str) -> TrailResult<Option<IosPairRecord>> {
        UsbMuxdClient::read_pair_record(self, udid).await
    }
}

fn open_listener(path: &str) -> TrailResult<UsbMuxdSocket> {
    let socket = UsbMuxdSocket::connect(path, None)?;
    socket.send(&usbmuxd_wire::encode(request("Listen"), 1)?)?;
    let result = read_message(&socket)?;
    if result.get("Number").and_then(plist::Value::as_signed_integer) != Some(0) {
        socket.close();
        return Err(unavailable("usbmuxd refused the Listen request."));
    }
    Ok(socket)
}

fn start_reader(socket: Arc<UsbMuxdSocket>, sender: ThrowingEventSender<UsbMuxdEvent, TrailError>) {
    let closer = socket.clone();
    sender.on_termination(move |_| closer.close());
    let failed = sender.clone();
    let reader = std::thread::Builder::new().name("trail-usbmuxd-listen".to_owned()).spawn(move || {
        loop {
            let message = match read_message(&socket) {
                Ok(message) => message,
                Err(error) => {
                    socket.close();
                    sender.fail(error);
                    return;
                }
            };
            let mux_id = message.get("DeviceID").and_then(plist::Value::as_signed_integer);
            let event = match message.get("MessageType").and_then(plist::Value::as_string) {
                Some("Attached") => device(&message).map(UsbMuxdEvent::Attached),
                Some("Detached") => mux_id.map(|mux_id| UsbMuxdEvent::Detached { mux_id }),
                Some("Paired") => mux_id.map(|mux_id| UsbMuxdEvent::Paired { mux_id }),
                // Result… carries nothing presence needs.
                _ => None,
            };
            if let Some(event) = event {
                sender.send(event);
            }
        }
    });
    if let Err(error) = reader {
        LOG_USBMUXD.debug("usbmuxd reader thread not started", &[("error", LogValue::error(&error))]);
        failed.fail(unavailable("The usbmuxd connection could not be read."));
    }
}

fn request(message_type: &str) -> plist::Dictionary {
    let mut message = plist::Dictionary::new();
    message.insert("MessageType".to_owned(), message_type.into());
    message.insert("ClientVersionString".to_owned(), PROG_NAME.into());
    message.insert("ProgName".to_owned(), PROG_NAME.into());
    message.insert("kLibUSBMuxVersion".to_owned(), plist::Value::Integer(3_i64.into()));
    message
}

fn read_message(socket: &UsbMuxdSocket) -> TrailResult<plist::Dictionary> {
    let header = usbmuxd_wire::decode_header(&socket.receive(usbmuxd_wire::HEADER_LENGTH)?)?;
    let body = socket.receive(header.body_length())?;
    usbmuxd_wire::decode_body(&body)
}

fn device(message: &plist::Dictionary) -> Option<UsbMuxdDevice> {
    let entry = || {
        let mux_id = message.get("DeviceID")?.as_signed_integer()?;
        let properties = message.get("Properties")?.as_dictionary()?;
        let udid = properties.get("SerialNumber")?.as_string().filter(|udid| !udid.is_empty())?;
        Some((mux_id, properties, udid))
    };
    let Some((mux_id, properties, udid)) = entry() else {
        LOG_USBMUXD.debug("usbmuxd device entry without an id or serial number was skipped", &[]);
        return None;
    };
    if !IosDeviceUdid::is_well_formed(udid) {
        // The value later names files; a malformed one is ignored rather than trusted.
        LOG_USBMUXD.debug(
            "usbmuxd device entry with a malformed serial number was skipped",
            &[("mux", LogValue::private(mux_id)), ("length", LogValue::private(udid.len()))],
        );
        return None;
    }
    let transport = match properties.get("ConnectionType").and_then(plist::Value::as_string) {
        Some("USB") => DeviceTransport::Usb,
        Some("Network") => DeviceTransport::Network,
        _ => {
            LOG_USBMUXD.debug(
                "usbmuxd device entry with an unknown connection type was skipped",
                &[("mux", LogValue::private(mux_id))],
            );
            return None;
        }
    };
    let mut network_address = None;
    if transport == DeviceTransport::Network {
        match properties.get("NetworkAddress").and_then(plist::Value::as_data) {
            Some(data) => {
                network_address = network_address_text(data);
                if network_address.is_none() {
                    LOG_USBMUXD.debug(
                        "usbmuxd network entry with an unreadable NetworkAddress",
                        &[("mux", LogValue::private(mux_id)), ("length", LogValue::private(data.len()))],
                    );
                }
            }
            None => LOG_USBMUXD
                .debug("usbmuxd network entry without a NetworkAddress", &[("mux", LogValue::private(mux_id))]),
        }
    }
    Some(UsbMuxdDevice { mux_id, udid: udid.to_owned(), transport, network_address })
}

/// Reads the `sockaddr` usbmuxd puts in `Properties.NetworkAddress` (Darwin layout: byte 0 length,
/// byte 1 family; `sockaddr_in` keeps the IPv4 address at 4..<8, `sockaddr_in6` the IPv6 one at
/// 8..<24). Link-local text carries no scope: the scope id lives outside those 16 bytes.
pub(crate) fn network_address_text(data: &[u8]) -> Option<String> {
    const INET: u8 = 2;
    const INET6: u8 = 30;
    match *data.get(1)? {
        INET => {
            let octets: [u8; 4] = data.get(4..8)?.try_into().ok()?;
            Some(std::net::Ipv4Addr::from(octets).to_string())
        }
        INET6 => {
            let octets: [u8; 16] = data.get(8..24)?.try_into().ok()?;
            Some(Ipv6Addr::from(octets).to_string())
        }
        _ => None,
    }
}

fn unavailable(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message)
}
