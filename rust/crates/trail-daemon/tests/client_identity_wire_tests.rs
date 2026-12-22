//! The name a client sends with a request, and the kind it may claim.

use std::time::SystemTime;

use hyper::header::{HeaderMap, HeaderName, HeaderValue};
use trail_base::TrailErrorCode;
use trail_daemon::wire::DaemonWireHeaders;
use trail_remote::{DaemonRemoteRequest, DaemonRemoteRequestCaller, RemoteClientRecord};
use trail_runtime::{SessionClientKind, SessionClientName, SessionOwnerRequest};

#[test]
fn the_client_name_header_is_percent_decoded_and_sanitized() {
    let decoded = |header| DaemonWireHeaders::client_name(Some(header));
    assert_eq!(decoded("Trail%20%C2%B7%20lane-1").as_deref(), Some("Trail · lane-1"));
    assert_eq!(decoded("Claude%20Code").as_deref(), Some("Claude Code"));
    assert_eq!(DaemonWireHeaders::client_name(None), None);
    assert_eq!(decoded("%0A%20"), None);
    // Not percent-decodable: shown as nothing, never an error.
    assert_eq!(decoded("%E0%A4%A"), None);
    let long = "a".repeat(200);
    assert_eq!(decoded(&long).map(|name| name.len()), Some(SessionClientName::MAXIMUM_BYTES));
}

#[tokio::test]
async fn a_paired_device_is_named_by_its_pairing_record_whatever_its_header_says() {
    let headers = |name: Option<&str>| {
        let mut headers = HeaderMap::new();
        if let Some(name) = name {
            let header = HeaderName::from_bytes(DaemonWireHeaders::CLIENT_NAME.as_bytes()).unwrap();
            headers.insert(header, HeaderValue::from_str(name).unwrap());
        }
        headers
    };
    let record = RemoteClientRecord {
        client_id: "client-1".to_owned(),
        device_name: " Ada's iPhone\u{7} ".to_owned(),
        device_model: "iPhone18,1".to_owned(),
        key_fingerprint: "00".to_owned(),
        certificate_der: vec![1],
        paired_at: SystemTime::now(),
        last_seen_at: None,
    };
    let caller = |client| Some(DaemonRemoteRequestCaller { client, source_address: Some("192.0.2.1".to_owned()) });
    DaemonRemoteRequest::with_caller(caller(Some(record)), async {
        let named = DaemonWireHeaders::client_name_of(&headers(Some("Trail%20Desktop")));
        assert_eq!(named.as_deref(), Some("Ada's iPhone"));
        assert_eq!(DaemonWireHeaders::client_name_of(&headers(None)).as_deref(), Some("Ada's iPhone"));
    })
    .await;
    // Pairing, before a record exists: no name, and never the header's.
    DaemonRemoteRequest::with_caller(caller(None), async {
        assert_eq!(DaemonWireHeaders::client_name_of(&headers(Some("Claude%20Code"))), None);
    })
    .await;
}

#[test]
fn a_client_cannot_claim_the_daemon_kind() {
    let refused = trail_wire::session_client_kind(trail_api::ClientKind::Daemon, false).unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    let cli = trail_wire::session_client_kind(trail_api::ClientKind::Cli, false).unwrap();
    assert_eq!(cli, trail_runtime::SessionClientKind::Cli);
}

#[test]
fn owners_keep_the_sanitized_name() {
    let owner = SessionOwnerRequest::new(
        SessionClientKind::Cli,
        "cli-1",
        "input.tap",
        "corr",
        Some(" Claude\u{7} Code "),
    )
    .unwrap();
    assert_eq!(owner.client_name.as_deref(), Some("Claude Code"));
}
