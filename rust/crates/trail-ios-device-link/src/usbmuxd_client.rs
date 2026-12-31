use std::fmt;
use std::io::ErrorKind;
use std::net::Ipv6Addr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{
    Buffering, ThrowingEventSender, ThrowingEventStream, TrailError, TrailErrorCode, TrailResult, throwing_event_stream,
};
use trail_device::DeviceTransport;
use trail_host::directory_watch::{DirectoryWatch, DirectoryWatchEvent};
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

/// Where the network discovery reads this computer's pair record of a phone (the `HostID` for the
/// `authTag` match and the bytes the device library connects with).
#[async_trait]
pub trait IosPairRecordReading: Send + Sync {
    async fn read_pair_record(&self, udid: &str) -> TrailResult<Option<IosPairRecord>>;
}

/// Where the Linux distributions install it.
#[cfg(not(windows))]
const USBMUXD_PROGRAMS: [&str; 2] = ["/usr/sbin/usbmuxd", "/usr/bin/usbmuxd"];
/// Where it keeps the pair records.
#[cfg(not(windows))]
const USBMUXD_PAIR_RECORDS: &str = "/var/lib/lockdown";
#[cfg(windows)]
const USBMUXD_PAIR_RECORDS: &str = r"C:\ProgramData\Apple\Lockdown";
const PAIR_RECORD_EXTENSION: &str = "plist";
/// A usbmuxd that is starting makes its socket a moment before it answers on it: how many times to
/// look for the answer, and how far apart.
const SOCKET_CHECKS: u32 = 20;
const SOCKET_CHECK_INTERVAL: Duration = Duration::from_millis(50);

/// Client of usbmuxd (plist protocol), on Windows the service Apple Devices and iTunes install: a
/// `ListDevices` snapshot and a `Listen` event stream. No lockdown and no TLS here, so presence
/// stays cheap.
#[derive(Debug, Clone)]
pub struct UsbMuxdClient {
    socket_path: String,
    request_timeout: Duration,
    /// Set where usbmuxd is up only while a device is on a cable: the folder of its pair records.
    pair_records: Option<PathBuf>,
}

impl Default for UsbMuxdClient {
    /// The system's usbmuxd. On Linux the first cable starts it and the last one ends it. On Windows
    /// it is up only where the person installed Apple's software.
    fn default() -> Self {
        let client = Self::new(Self::DEFAULT_SOCKET_PATH);
        if cfg!(any(target_os = "linux", windows)) {
            client.runs_only_with_devices(USBMUXD_PAIR_RECORDS)
        } else {
            client
        }
    }
}

impl UsbMuxdClient {
    #[cfg(not(windows))]
    pub const DEFAULT_SOCKET_PATH: &'static str = "/var/run/usbmuxd";
    /// Where Apple's service for Windows listens.
    #[cfg(windows)]
    pub const DEFAULT_SOCKET_PATH: &'static str = "127.0.0.1:27015";
    pub const DEFAULT_REQUEST_TIMEOUT: Duration = Duration::from_secs(5);

    pub fn new(socket_path: impl Into<String>) -> Self {
        Self { socket_path: socket_path.into(), request_timeout: Self::DEFAULT_REQUEST_TIMEOUT, pair_records: None }
    }

    #[must_use]
    pub fn request_timeout(mut self, timeout: Duration) -> Self {
        self.request_timeout = timeout;
        self
    }

    /// usbmuxd is up only while a device is on a cable: its absence means no device, and what it
    /// would answer about pairings is read from the folder where it keeps them.
    #[must_use]
    pub fn runs_only_with_devices(mut self, pair_records: impl Into<PathBuf>) -> Self {
        self.pair_records = Some(pair_records.into());
        self
    }

    /// Fails when usbmuxd does not answer; when it may be off for lack of a device, only when it is
    /// not installed either. Apple's service for Windows does not wait for a device: off is off.
    pub async fn probe(&self) -> TrailResult<usize> {
        #[cfg(windows)]
        let is_installed = false;
        #[cfg(not(windows))]
        let is_installed = USBMUXD_PROGRAMS.iter().any(|path| Path::new(path).exists());
        if !is_installed && self.is_off_without_devices().await {
            return Err(unavailable("usbmuxd is not installed."));
        }
        Ok(self.list_devices().await?.len())
    }

    pub(crate) async fn is_off_without_devices(&self) -> bool {
        if self.pair_records.is_none() {
            return false;
        }
        let path = self.socket_path.clone();
        match tokio::task::spawn_blocking(move || UsbMuxdSocket::is_served(&path)).await {
            Ok(is_served) => !is_served,
            Err(error) => {
                LOG_USBMUXD.debug("the usbmuxd check ended early", &[("error", LogValue::error(&error))]);
                false
            }
        }
    }

    /// Returns when usbmuxd may listen again: one that is off for lack of a device when its socket is
    /// back, any other after `delay`.
    pub(crate) async fn wait_until_back(&self, delay: Duration) {
        if self.is_off_without_devices().await {
            self.wait_until_started(delay).await;
        } else {
            tokio::time::sleep(delay).await;
        }
    }

    /// For a usbmuxd that was found off for lack of a device: returns when its socket is there, at once
    /// if it started meanwhile, or after `delay` where the socket cannot be watched.
    pub(crate) async fn wait_until_started(&self, delay: Duration) {
        if cfg!(unix) {
            match self.wait_for_socket().await {
                Ok(()) => return,
                Err(error) => {
                    LOG_USBMUXD.debug("the usbmuxd socket was not watched", &[("error", LogValue::error(&error))]);
                }
            }
        }
        tokio::time::sleep(delay).await;
    }

    async fn wait_for_socket(&self) -> std::io::Result<()> {
        let folder = Path::new(&self.socket_path).parent().ok_or(ErrorKind::NotFound)?;
        // Before the first look, so a socket made after it is told.
        let mut watch = DirectoryWatch::start(folder)?;
        loop {
            for _ in 0..SOCKET_CHECKS {
                if !self.is_off_without_devices().await {
                    return Ok(());
                }
                tokio::time::sleep(SOCKET_CHECK_INTERVAL).await;
            }
            if watch.next().await? == DirectoryWatchEvent::MovedOrRemoved {
                return Err(ErrorKind::NotFound.into());
            }
        }
    }

    /// The devices attached right now.
    pub async fn list_devices(&self) -> TrailResult<Vec<UsbMuxdDevice>> {
        if self.is_off_without_devices().await {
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

    /// The phones with a pair record in usbmuxd's folder, whoever paired them; none where only
    /// usbmuxd itself can read it.
    pub fn paired_udids(&self) -> Vec<String> {
        let Some(folder) = &self.pair_records else { return Vec::new() };
        let entries = match std::fs::read_dir(folder) {
            Ok(entries) => entries,
            Err(error) => {
                LOG_USBMUXD.debug("the pair records were not listed", &[("error", LogValue::error(&error))]);
                return Vec::new();
            }
        };
        entries
            .filter_map(|entry| {
                let path = entry.ok()?.path();
                let udid = path.file_stem()?.to_str()?;
                let is_record = path.extension()? == PAIR_RECORD_EXTENSION && IosDeviceUdid::is_well_formed(udid);
                is_record.then(|| udid.to_owned())
            })
            .collect()
    }

    /// This computer's pair record for `udid`, read with `ReadPairRecord`. Answers even when usbmuxd
    /// does not list the phone. `None` when usbmuxd has no record for that UDID. The record holds the
    /// host private key: its bytes are never logged.
    pub async fn read_pair_record(&self, udid: &str) -> TrailResult<Option<IosPairRecord>> {
        if let Some(folder) = self.pair_records.as_deref()
            && self.is_off_without_devices().await
        {
            return stored_pair_record(folder, udid);
        }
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
            pair_record(data).map(Some)
        })
        .await
    }

    /// A fixed-size, read-only greeting from Trail Mobile on the phone's loopback. No
    /// lockdown or device session. An older or absent app normally refuses the connection.
    pub(crate) async fn mobile_identity(&self, mux_id: i64) -> TrailResult<Option<[u8; 64]>> {
        let path = self.socket_path.clone();
        tokio::task::spawn_blocking(move || {
            let mut message = request("Connect");
            message.insert("DeviceID".to_owned(), mux_id.into());
            message.insert("PortNumber".to_owned(), i64::from(47411_u16.to_be()).into());
            let socket = UsbMuxdSocket::connect(&path, Some(Duration::from_millis(300)))?;
            socket.send(&usbmuxd_wire::encode(message, 1)?)?;
            let result = read_message(&socket)?;
            if result.get("Number").and_then(plist::Value::as_signed_integer) != Some(0) {
                return Ok(None);
            }
            let bytes = socket.receive(64)?;
            bytes.try_into().map(Some).map_err(|_| unavailable("The USB identity reply is incomplete."))
        })
        .await
        .map_err(|error| {
            LOG_USBMUXD.debug("USB identity request ended early", &[("error", LogValue::error(&error))]);
            unavailable("The usbmuxd request ended early.")
        })?
    }

    /// Attach, detach and pairing events, starting with an `Attached` per device already present.
    /// Ends with an error when usbmuxd goes away (or refuses to listen); dropping the stream closes
    /// the connection. When this returns, usbmuxd already counts the client as listening.
    pub async fn listen(&self) -> ThrowingEventStream<UsbMuxdEvent, TrailError> {
        self.open_events().await.unwrap_or_else(|error| {
            let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
            sender.fail(error);
            stream
        })
    }

    /// `listen`, failing at once when usbmuxd cannot be reached or refuses.
    pub(crate) async fn open_events(&self) -> TrailResult<ThrowingEventStream<UsbMuxdEvent, TrailError>> {
        let path = self.socket_path.clone();
        let opened = tokio::task::spawn_blocking(move || open_listener(&path)).await;
        let socket = opened.map_err(|error| {
            LOG_USBMUXD.debug("usbmuxd Listen ended early", &[("error", LogValue::error(&error))]);
            unavailable("The usbmuxd connection could not be opened.")
        })??;
        let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
        start_reader(Arc::new(socket), sender);
        Ok(stream)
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

/// The record as usbmuxd would hand it over: it keeps the same bytes in one file per phone.
fn stored_pair_record(folder: &Path, udid: &str) -> TrailResult<Option<IosPairRecord>> {
    // The UDID names the file.
    if !IosDeviceUdid::is_well_formed(udid) {
        return Ok(None);
    }
    match std::fs::read(folder.join(udid).with_extension(PAIR_RECORD_EXTENSION)) {
        Ok(data) => pair_record(&data).map(Some),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(unavailable(format!("The iPhone's pair record could not be read: {}.", error.kind()))),
    }
}

fn pair_record(data: &[u8]) -> TrailResult<IosPairRecord> {
    let host_id = usbmuxd_wire::decode_body(data)
        .ok()
        .and_then(|record| record.get("HostID").and_then(plist::Value::as_string).map(str::to_owned))
        .filter(|host_id| !host_id.is_empty())
        .ok_or_else(|| unavailable("usbmuxd returned a pair record without a HostID."))?;
    Ok(IosPairRecord::new(data.to_vec(), host_id))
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

fn unavailable(message: impl Into<String>) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message)
}
