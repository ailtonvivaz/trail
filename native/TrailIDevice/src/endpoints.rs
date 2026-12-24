//! How to reach a physical iPhone: one place decides, by UDID and transport (one path per transport).
//!
//! - `Usb` goes through usbmuxd, restricted to its USB entries.
//! - `Network` goes straight to the phone's IP (`DirectProvider`), from the endpoint the daemon registered after its own
//!   Bonjour discovery (`trail_idevice_direct_endpoint_set`). usbmuxd's Network entries are never used: there is no
//!   usbmuxd fallback on Wi-Fi.
//!
//! Every function that opens a connection by UDID (`generation`, lockdown readers, regional, DDI) builds its
//! provider with `provider_for`; nothing else constructs one.

use std::collections::HashMap;
use std::ffi::{CStr, c_char};
use std::future::Future;
use std::net::{IpAddr, SocketAddr, SocketAddrV6};
use std::pin::Pin;
use std::sync::{Mutex, MutexGuard, OnceLock};

use idevice::pairing_file::PairingFile;
use idevice::provider::IdeviceProvider;
use idevice::usbmuxd::{Connection, UsbmuxdAddr};
use idevice::{Idevice, IdeviceError};
use tokio::net::TcpStream;

use crate::generation::Failure;
use crate::{classify, json_string};

/// Where one phone is reachable on the network, and the pair record to talk to it with.
#[derive(Clone)]
pub(crate) struct DirectEndpoint {
    pub(crate) ip: IpAddr,
    pub(crate) pairing_file: PairingFile,
}

fn registry() -> MutexGuard<'static, HashMap<String, DirectEndpoint>> {
    static REGISTRY: OnceLock<Mutex<HashMap<String, DirectEndpoint>>> = OnceLock::new();
    // The map holds plain values: a poisoned lock (a panic elsewhere, which aborts anyway) leaves it consistent.
    REGISTRY
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub(crate) fn endpoint_set(udid: &str, endpoint: DirectEndpoint) {
    registry().insert(udid.to_string(), endpoint);
}

pub(crate) fn endpoint_clear(udid: &str) {
    registry().remove(udid);
}

pub(crate) fn endpoint_get(udid: &str) -> Option<DirectEndpoint> {
    registry().get(udid).cloned()
}

/// How a call reaches the phone. ABI encoding (`transport` argument): `0` = USB, anything else = network.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Transport {
    Usb,
    Network,
}

impl Transport {
    pub(crate) fn from_abi(value: u32) -> Self {
        if value == 0 { Transport::Usb } else { Transport::Network }
    }
}

/// Longest a direct TCP connect waits (a sleeping or unreachable phone must fail fast, not hang).
const DIRECT_CONNECT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

/// A direct TCP connection to the phone's IP (`TCP_NODELAY`, IPv4 or IPv6 with scope 0) with the endpoint's pair record.
#[derive(Debug)]
pub(crate) struct DirectProvider {
    addr: IpAddr,
    pairing_file: PairingFile,
    label: String,
}

impl DirectProvider {
    pub(crate) fn new(endpoint: DirectEndpoint, label: &str) -> Self {
        Self { addr: endpoint.ip, pairing_file: endpoint.pairing_file, label: label.to_string() }
    }
}

impl IdeviceProvider for DirectProvider {
    fn connect(&self, port: u16) -> Pin<Box<dyn Future<Output = Result<Idevice, IdeviceError>> + Send>> {
        let addr = self.addr;
        let label = self.label.clone();
        Box::pin(async move {
            let socket_addr = match addr {
                IpAddr::V4(_) => SocketAddr::new(addr, port),
                IpAddr::V6(ipv6) => SocketAddr::V6(SocketAddrV6::new(ipv6, port, 0, 0)),
            };
            let stream = match tokio::time::timeout(DIRECT_CONNECT_TIMEOUT, TcpStream::connect(socket_addr)).await {
                Ok(result) => result?,
                Err(_) => {
                    return Err(IdeviceError::Socket(std::io::Error::new(
                        std::io::ErrorKind::TimedOut,
                        format!("connect to {socket_addr} timed out"),
                    )));
                }
            };
            stream.set_nodelay(true)?;
            Ok(Idevice::new(Box::new(stream), label))
        })
    }

    fn label(&self) -> &str {
        &self.label
    }

    fn get_pairing_file(&self) -> Pin<Box<dyn Future<Output = Result<PairingFile, IdeviceError>> + Send>> {
        let pairing_file = self.pairing_file.clone();
        Box::pin(async move { Ok(pairing_file) })
    }
}

/// The one way to build a provider for `udid` over `transport`; `label` names the connection for usbmuxd and logs.
pub(crate) async fn provider_for(udid: &str, transport: Transport, label: &str) -> Result<Box<dyn IdeviceProvider>, Failure> {
    match transport {
        Transport::Usb => {
            let addr = UsbmuxdAddr::default();
            let mut mux = addr.connect(0).await.map_err(|error| classify(&error))?;
            let devices = mux.get_devices().await.map_err(|error| classify(&error))?;
            let device = devices
                .into_iter()
                .find(|device| device.udid == udid && matches!(device.connection_type, Connection::Usb))
                .ok_or_else(|| ("not_found", "the device is not reachable over USB".to_string()))?;
            Ok(Box::new(device.to_provider(addr, label)))
        }
        Transport::Network => {
            let endpoint = endpoint_get(udid).ok_or_else(|| ("not_found", "the device is not on the network".to_string()))?;
            Ok(Box::new(DirectProvider::new(endpoint, label)))
        }
    }
}

/// Registers (or replaces) the direct endpoint of `udid`: its IP (textual, v4 or v6) and its pair record (plist bytes),
/// as a malloc'd JSON envelope `{"ok":true,"error":null}` or `{"ok":false,"error":{"kind":"other","message":"..."}}`.
/// Free the result with `trail_idevice_string_free`. Returns null only for an invalid `udid`/`ip` pointer.
///
/// # Safety
/// `udid` and `ip` must be null or valid NUL-terminated C strings; `pair_record` must be null or point to
/// `pair_record_len` readable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_direct_endpoint_set(
    udid: *const c_char,
    ip: *const c_char,
    pair_record: *const u8,
    pair_record_len: usize,
) -> *mut c_char {
    let (Some(udid), Some(ip)) = (unsafe { c_str(udid) }, unsafe { c_str(ip) }) else {
        return std::ptr::null_mut();
    };
    let record: &[u8] = if pair_record.is_null() || pair_record_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(pair_record, pair_record_len) }
    };
    let json = match build_endpoint(ip, record) {
        Ok(endpoint) => {
            endpoint_set(udid, endpoint);
            r#"{"ok":true,"error":null}"#.to_string()
        }
        Err(message) => format!(r#"{{"ok":false,"error":{{"kind":"other","message":{}}}}}"#, json_string(&message)),
    };
    crate::c_string_into_raw(json)
}

/// Forgets the direct endpoint of `udid`. Idempotent; a null or invalid `udid` is a no-op.
///
/// # Safety
/// `udid` must be null or a valid NUL-terminated C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_direct_endpoint_clear(udid: *const c_char) {
    if let Some(udid) = unsafe { c_str(udid) } {
        endpoint_clear(udid);
    }
}

fn build_endpoint(ip: &str, pair_record: &[u8]) -> Result<DirectEndpoint, String> {
    let ip: IpAddr = ip.parse().map_err(|error| format!("invalid IP address {ip:?}: {error}"))?;
    if pair_record.is_empty() {
        return Err("empty pair record".to_string());
    }
    let pairing_file = PairingFile::from_bytes(pair_record).map_err(|error| format!("invalid pair record: {error}"))?;
    Ok(DirectEndpoint { ip, pairing_file })
}

unsafe fn c_str<'a>(pointer: *const c_char) -> Option<&'a str> {
    if pointer.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(pointer) }.to_str().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn endpoint(ip: &str) -> DirectEndpoint {
        DirectEndpoint { ip: ip.parse().unwrap(), pairing_file: test_pairing() }
    }

    fn test_pairing() -> PairingFile {
        PairingFile::from_bytes(&test_record()).expect("test pair record parses")
    }

    /// A structurally valid pair record with throwaway bytes (the parser wraps them, it does not verify them).
    fn test_record() -> Vec<u8> {
        let data = |bytes: &[u8]| plist::Value::Data(bytes.to_vec());
        let mut dict = plist::Dictionary::new();
        for key in ["DeviceCertificate", "HostCertificate", "RootCertificate", "HostPrivateKey", "RootPrivateKey"] {
            dict.insert(key.into(), data(&[0x30, 0x03, 0x02, 0x01, 0xff]));
        }
        dict.insert("EscrowBag".into(), data(b"bag"));
        dict.insert("SystemBUID".into(), "buid".into());
        dict.insert("HostID".into(), "host".into());
        dict.insert("WiFiMACAddress".into(), "00:00:00:00:00:00".into());
        dict.insert("UDID".into(), "test".into());
        let mut out = Vec::new();
        plist::Value::Dictionary(dict).to_writer_xml(&mut out).unwrap();
        out
    }

    fn runtime() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap()
    }

    #[test]
    fn transport_decoding() {
        assert_eq!(Transport::from_abi(0), Transport::Usb);
        assert_eq!(Transport::from_abi(1), Transport::Network);
        assert_eq!(Transport::from_abi(7), Transport::Network);
    }

    #[test]
    fn endpoint_set_get_replace_clear() {
        let udid = "test-set-get-clear";
        assert!(endpoint_get(udid).is_none());
        endpoint_set(udid, endpoint("192.168.0.5"));
        assert_eq!(endpoint_get(udid).unwrap().ip, "192.168.0.5".parse::<IpAddr>().unwrap());
        endpoint_set(udid, endpoint("fe80::1"));
        assert_eq!(endpoint_get(udid).unwrap().ip, "fe80::1".parse::<IpAddr>().unwrap());
        endpoint_clear(udid);
        assert!(endpoint_get(udid).is_none());
        endpoint_clear(udid);
    }

    #[test]
    fn network_without_endpoint_is_not_found() {
        let result = runtime().block_on(provider_for("test-no-endpoint", Transport::Network, "t"));
        let (kind, message) = result.err().expect("no endpoint fails");
        assert_eq!(kind, "not_found");
        assert!(message.contains("not on the network"));
    }

    #[test]
    fn network_with_endpoint_is_the_direct_provider() {
        let udid = "test-with-endpoint";
        endpoint_set(udid, endpoint("10.1.2.3"));
        let provider = runtime().block_on(provider_for(udid, Transport::Network, "trail-test")).expect("provider");
        assert_eq!(provider.label(), "trail-test");
        let pairing = runtime().block_on(provider.get_pairing_file());
        assert!(pairing.is_ok());
        assert!(format!("{provider:?}").contains("10.1.2.3"));
        endpoint_clear(udid);
    }

    #[test]
    fn abi_rejects_bad_input_without_crashing() {
        let record = test_record();
        let udid = std::ffi::CString::new("test-abi").unwrap();
        let ip = std::ffi::CString::new("10.0.0.9").unwrap();
        let bad_ip = std::ffi::CString::new("not-an-ip").unwrap();
        unsafe {
            assert!(trail_idevice_direct_endpoint_set(std::ptr::null(), ip.as_ptr(), std::ptr::null(), 0).is_null());
            assert!(trail_idevice_direct_endpoint_set(udid.as_ptr(), std::ptr::null(), std::ptr::null(), 0).is_null());
            let cases: [(&std::ffi::CString, &[u8]); 2] = [(&ip, &[]), (&bad_ip, &record)];
            for (ip, bytes) in cases {
                let pointer = if bytes.is_empty() { std::ptr::null() } else { bytes.as_ptr() };
                let raw = trail_idevice_direct_endpoint_set(udid.as_ptr(), ip.as_ptr(), pointer, bytes.len());
                let json = CStr::from_ptr(raw).to_str().unwrap().to_string();
                crate::trail_idevice_string_free(raw);
                assert!(json.starts_with(r#"{"ok":false"#), "{json}");
            }
            let garbage = b"not a plist";
            let raw = trail_idevice_direct_endpoint_set(udid.as_ptr(), ip.as_ptr(), garbage.as_ptr(), garbage.len());
            let json = CStr::from_ptr(raw).to_str().unwrap().to_string();
            crate::trail_idevice_string_free(raw);
            assert!(json.starts_with(r#"{"ok":false"#), "{json}");
            assert!(endpoint_get("test-abi").is_none());

            let raw = trail_idevice_direct_endpoint_set(udid.as_ptr(), ip.as_ptr(), record.as_ptr(), record.len());
            let json = CStr::from_ptr(raw).to_str().unwrap().to_string();
            crate::trail_idevice_string_free(raw);
            assert_eq!(json, r#"{"ok":true,"error":null}"#);
            assert!(endpoint_get("test-abi").is_some());
            trail_idevice_direct_endpoint_clear(udid.as_ptr());
            trail_idevice_direct_endpoint_clear(udid.as_ptr());
            trail_idevice_direct_endpoint_clear(std::ptr::null());
            assert!(endpoint_get("test-abi").is_none());
        }
    }
}
