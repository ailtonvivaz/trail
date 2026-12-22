//! What the remote access tests share.
#![allow(dead_code)]

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use trail_base::{TrailError, TrailResult};
use trail_remote::testing::TestDeviceKey;
use trail_remote::{RemoteAccessService, RemoteAccessServiceOptions, RemoteClientRecord, RemoteClientStore};

/// `date` moved by `seconds`, either way.
pub fn adding(date: SystemTime, seconds: f64) -> SystemTime {
    if seconds >= 0.0 {
        date + Duration::from_secs_f64(seconds)
    } else {
        date - Duration::from_secs_f64(-seconds)
    }
}

/// The `reason` a refusal carries.
pub fn reason(error: &TrailError) -> Option<String> {
    error.detail_value("reason").map(str::to_owned)
}

/// The reason a call refused with; `None` when it did not fail.
pub fn refusal<T>(result: TrailResult<T>) -> Option<String> {
    result.err().and_then(|error| reason(&error))
}

/// A paired client with a fresh key and a placeholder certificate.
pub fn record() -> RemoteClientRecord {
    let id = uuid::Uuid::new_v4().simple().to_string();
    RemoteClientRecord {
        client_id: format!("client-{}", &id[..8]),
        device_name: "iPhone".to_owned(),
        device_model: "iPhone18,1".to_owned(),
        key_fingerprint: RemoteClientStore::key_fingerprint(&TestDeviceKey::generate().subject_public_key_info()),
        certificate_der: vec![1],
        paired_at: SystemTime::now(),
        last_seen_at: None,
    }
}

/// A signing request from a fresh device key.
pub fn signing_request() -> Vec<u8> {
    TestDeviceKey::generate().signing_request("iPhone")
}

/// Remote access kept in `directory`, with no listener and no local network lookup of device
/// names (a LAN-looking origin would wait out its timeout).
pub fn service(directory: &Path, port: i64) -> RemoteAccessService {
    let mut options = RemoteAccessServiceOptions::new(directory, None);
    options.mac_name = "Test Mac".to_owned();
    options.port = port;
    options.name_resolver = Arc::new(|_, _| Box::pin(async { None }));
    RemoteAccessService::new(options)
}
