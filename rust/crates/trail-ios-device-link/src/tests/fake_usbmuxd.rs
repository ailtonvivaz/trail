//! A usbmuxd stand-in where the system's would be, a unix socket in a temp directory or a local port on Windows: answers `ListDevices`, and for `Listen`
//! replies `Result`, replays what is attached and then pushes `attach`/`detach` as they happen.

use std::io::{Read, Write};
use std::net::Shutdown;
#[cfg(windows)]
use std::net::{TcpListener as Listener, TcpStream as Stream};
#[cfg(unix)]
use std::os::unix::net::{UnixListener as Listener, UnixStream as Stream};
use std::sync::{Arc, Mutex};

use crate::locked;
use crate::usbmuxd_wire;

#[derive(Debug, Clone)]
pub(super) struct FakeMuxDevice {
    mux_id: i64,
    udid: String,
    connection_type: &'static str,
}

impl FakeMuxDevice {
    pub fn usb(mux_id: i64, udid: &str) -> Self {
        Self { mux_id, udid: udid.to_owned(), connection_type: "USB" }
    }

    pub fn network(mux_id: i64, udid: &str) -> Self {
        Self { mux_id, udid: udid.to_owned(), connection_type: "Network" }
    }

    fn attached_message(&self) -> plist::Dictionary {
        let mut properties = plist::Dictionary::new();
        properties.insert("DeviceID".to_owned(), integer(self.mux_id));
        properties.insert("SerialNumber".to_owned(), self.udid.as_str().into());
        properties.insert("ConnectionType".to_owned(), self.connection_type.into());
        properties.insert("ProductID".to_owned(), integer(4776));
        let mut message = event("Attached", self.mux_id);
        message.insert("Properties".to_owned(), plist::Value::Dictionary(properties));
        message
    }
}

fn integer(value: i64) -> plist::Value {
    plist::Value::Integer(value.into())
}

fn event(message_type: &str, mux_id: i64) -> plist::Dictionary {
    let mut message = plist::Dictionary::new();
    message.insert("MessageType".to_owned(), message_type.into());
    message.insert("DeviceID".to_owned(), integer(mux_id));
    message
}

fn result(number: i64) -> plist::Dictionary {
    let mut message = plist::Dictionary::new();
    message.insert("MessageType".to_owned(), "Result".into());
    message.insert("Number".to_owned(), integer(number));
    message
}

#[derive(Default)]
struct State {
    devices: Vec<FakeMuxDevice>,
    listeners: Vec<(u64, Arc<Stream>)>,
    connections: Vec<(u64, Arc<Stream>)>,
    next_connection: u64,
    stopped: bool,
    mobile: Option<(i64, [u8; 64])>,
}

pub(super) struct FakeUsbMuxdServer {
    /// Removed when the server and whoever else holds it go.
    _directory: Arc<tempfile::TempDir>,
    pub path: String,
    state: Arc<Mutex<State>>,
}

impl FakeUsbMuxdServer {
    /// A folder for a server's socket; under `/tmp` because a socket path is short.
    pub fn directory() -> Arc<tempfile::TempDir> {
        Arc::new(
            tempfile::Builder::new()
                .prefix("tm-")
                .tempdir_in(if cfg!(unix) { "/tmp".into() } else { std::env::temp_dir() })
                .unwrap(),
        )
    }

    #[cfg(unix)]
    pub fn path_in(directory: &tempfile::TempDir) -> String {
        directory.path().join("mux").to_str().unwrap().to_owned()
    }

    pub fn new(devices: Vec<FakeMuxDevice>) -> Self {
        Self::start_in(Self::directory(), devices)
    }

    pub fn start_in(directory: Arc<tempfile::TempDir>, devices: Vec<FakeMuxDevice>) -> Self {
        #[cfg(unix)]
        let (path, listener) = {
            let path = Self::path_in(&directory);
            let listener = Listener::bind(&path).unwrap();
            (path, listener)
        };
        #[cfg(windows)]
        let (path, listener) = {
            let listener = Listener::bind("127.0.0.1:0").unwrap();
            (listener.local_addr().unwrap().to_string(), listener)
        };
        let state = Arc::new(Mutex::new(State { devices, ..State::default() }));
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
                    let id = state.next_connection;
                    state.connections.push((id, connection.clone()));
                    id
                };
                let shared = shared.clone();
                std::thread::spawn(move || serve(&shared, id, &connection));
            }
        });
        Self { _directory: directory, path, state }
    }

    pub fn mobile(&self, mux_id: i64, reply: [u8; 64]) {
        locked(&self.state).mobile = Some((mux_id, reply));
    }

    pub fn attach(&self, device: FakeMuxDevice) {
        let message = device.attached_message();
        let mut state = locked(&self.state);
        state.devices.push(device);
        for (_, listener) in &state.listeners {
            send(message.clone(), listener);
        }
    }

    pub fn detach(&self, mux_id: i64) {
        let mut state = locked(&self.state);
        state.devices.retain(|device| device.mux_id != mux_id);
        for (_, listener) in &state.listeners {
            send(event("Detached", mux_id), listener);
        }
    }

    /// Drops every client, as a usbmuxd restart would.
    pub fn drop_clients(&self) {
        let mut state = locked(&self.state);
        state.listeners.clear();
        for (_, connection) in std::mem::take(&mut state.connections) {
            // A client may have closed already.
            let _ = connection.shutdown(Shutdown::Both);
        }
    }
}

impl Drop for FakeUsbMuxdServer {
    fn drop(&mut self) {
        locked(&self.state).stopped = true;
        self.drop_clients();
        // Wakes the accept loop so it sees the stop.
        let _ = Stream::connect(&self.path);
    }
}

fn serve(state: &Mutex<State>, id: u64, connection: &Arc<Stream>) {
    while let Some(request) = read_request(connection) {
        match request.get("MessageType").and_then(plist::Value::as_string) {
            Some("ListDevices") => {
                let list = locked(state)
                    .devices
                    .iter()
                    .map(|device| plist::Value::Dictionary(device.attached_message()))
                    .collect();
                let mut reply = plist::Dictionary::new();
                reply.insert("DeviceList".to_owned(), plist::Value::Array(list));
                send(reply, connection);
            }
            Some("Connect") => {
                let port = request.get("PortNumber").and_then(plist::Value::as_signed_integer);
                let device = request.get("DeviceID").and_then(plist::Value::as_signed_integer);
                if let Some((mux_id, reply)) = locked(state).mobile
                    && device == Some(mux_id)
                    && port == Some(i64::from(47411_u16.to_be()))
                {
                    send(result(0), connection);
                    connection.as_ref().write_all(&reply).unwrap();
                } else {
                    send(result(3), connection);
                }
                break;
            }
            Some("Listen") => {
                // Under the lock, so no attach or detach slips between the replay and the listen.
                let mut state = locked(state);
                send(result(0), connection);
                for device in &state.devices {
                    send(device.attached_message(), connection);
                }
                state.listeners.push((id, connection.clone()));
            }
            _ => send(result(1), connection),
        }
    }
    let mut state = locked(state);
    state.listeners.retain(|(other, _)| *other != id);
    state.connections.retain(|(other, _)| *other != id);
}

fn read_request(mut connection: &Stream) -> Option<plist::Dictionary> {
    let mut header = [0; usbmuxd_wire::HEADER_LENGTH];
    connection.read_exact(&mut header).ok()?;
    let header = usbmuxd_wire::decode_header(&header).ok()?;
    let mut body = vec![0; header.body_length()];
    connection.read_exact(&mut body).ok()?;
    usbmuxd_wire::decode_body(&body).ok()
}

fn send(message: plist::Dictionary, mut connection: &Stream) {
    let data = usbmuxd_wire::encode(message, 1).unwrap();
    // A client that left is noticed by its reader.
    let _ = connection.write_all(&data);
}
