//! The same hostile request is refused by the REST guard and by the WebSocket upgrade, with the
//! same code; an authorized request passes both; state files refuse a link put in their place.

use std::future::poll_fn;
use std::pin::Pin;
use std::sync::Arc;

use hyper::body::Body;
use hyper::header::{HeaderMap, HeaderValue};
use hyper::{Response, StatusCode};
use serde_json::Value;
use trail_api::ProtocolVersion;
use trail_base::TrailErrorCode;
use trail_daemon::infrastructure::{DaemonBearerToken, DaemonRequestSecurityPolicy};
use trail_daemon::wire::{
    DaemonCorrelationIdGenerating, DaemonRequestGuard, DaemonWireBody, DaemonWireHeaders, DaemonWireProtocol,
};
use trail_logging::{Area, Logger};

const EXPECTED_HOST: &str = "127.0.0.1:49152";
const CORRELATION_ID: &str = "corr-security-matrix";

struct FixedCorrelationIdGenerator;

impl DaemonCorrelationIdGenerating for FixedCorrelationIdGenerator {
    fn make_correlation_id(&self) -> String {
        CORRELATION_ID.to_owned()
    }
}

enum Authorization {
    Absent,
    Valid,
    Literal(String),
}

struct RejectedRequestCase {
    name: &'static str,
    host: Option<&'static str>,
    origin: Option<&'static str>,
    authorization: Authorization,
    expected_code: TrailErrorCode,
    expected_status: u16,
}

fn rejected_request_cases() -> Vec<RejectedRequestCase> {
    vec![
        RejectedRequestCase {
            name: "missing credential",
            host: Some(EXPECTED_HOST),
            origin: None,
            authorization: Authorization::Absent,
            expected_code: TrailErrorCode::Unauthenticated,
            expected_status: 401,
        },
        RejectedRequestCase {
            name: "wrong credential",
            host: Some(EXPECTED_HOST),
            origin: None,
            authorization: Authorization::Literal(format!("Bearer {}", "e".repeat(64))),
            expected_code: TrailErrorCode::Unauthenticated,
            expected_status: 401,
        },
        RejectedRequestCase {
            name: "missing Host",
            host: None,
            origin: None,
            authorization: Authorization::Valid,
            expected_code: TrailErrorCode::Forbidden,
            expected_status: 403,
        },
        RejectedRequestCase {
            name: "Host alias",
            host: Some("localhost:49152"),
            origin: None,
            authorization: Authorization::Valid,
            expected_code: TrailErrorCode::Forbidden,
            expected_status: 403,
        },
        RejectedRequestCase {
            name: "Host suffix attack",
            host: Some("127.0.0.1:49152.attacker.invalid"),
            origin: None,
            authorization: Authorization::Valid,
            expected_code: TrailErrorCode::Forbidden,
            expected_status: 403,
        },
        RejectedRequestCase {
            name: "browser Origin",
            host: Some(EXPECTED_HOST),
            origin: Some("https://attacker.invalid"),
            authorization: Authorization::Valid,
            expected_code: TrailErrorCode::Forbidden,
            expected_status: 403,
        },
    ]
}

fn headers(
    host: Option<&str>,
    origin: Option<&str>,
    authorization: &Authorization,
    token: &DaemonBearerToken,
) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(
        DaemonWireHeaders::PROTOCOL_VERSION,
        HeaderValue::from_str(&DaemonWireProtocol::text(ProtocolVersion::CURRENT)).unwrap(),
    );
    if let Some(host) = host {
        headers.insert("host", HeaderValue::from_str(host).unwrap());
    }
    if let Some(origin) = origin {
        headers.insert("origin", HeaderValue::from_str(origin).unwrap());
    }
    match authorization {
        Authorization::Absent => {}
        Authorization::Valid => {
            headers.insert("authorization", HeaderValue::from_str(&format!("Bearer {}", token.raw_value())).unwrap());
        }
        Authorization::Literal(value) => {
            headers.insert("authorization", HeaderValue::from_str(value).unwrap());
        }
    }
    headers
}

fn guard(token: &DaemonBearerToken) -> DaemonRequestGuard {
    DaemonRequestGuard::with_policy(
        DaemonRequestSecurityPolicy::new(EXPECTED_HOST, token.clone()),
        Logger::new(Area::Daemon, "request-guard"),
        Arc::new(FixedCorrelationIdGenerator),
    )
}

async fn body_bytes(mut body: DaemonWireBody) -> Vec<u8> {
    let mut collected = Vec::new();
    while let Some(frame) = poll_fn(|context| Pin::new(&mut body).poll_frame(context)).await {
        if let Ok(data) = frame.unwrap().into_data() {
            collected.extend_from_slice(&data);
        }
    }
    collected
}

#[tokio::test]
async fn the_rest_guard_and_the_web_socket_upgrade_refuse_the_same_hostile_request() {
    let token = DaemonBearerToken::new("a".repeat(64)).unwrap();
    let guard = guard(&token);
    for case in rejected_request_cases() {
        let headers = headers(case.host, case.origin, &case.authorization, &token);
        let response = guard
            .intercept(&headers, "security.matrix", async {
                panic!("a rejected REST request crossed the authorization boundary: {}", case.name)
            })
            .await;
        assert_eq!(response.status().as_u16(), case.expected_status, "{}", case.name);
        let envelope: Value = serde_json::from_slice(&body_bytes(response.into_body()).await).unwrap();
        assert_eq!(envelope["error"]["code"], case.expected_code.to_string(), "{}", case.name);
        assert_eq!(envelope["error"]["correlationId"], CORRELATION_ID, "{}", case.name);

        let refused = guard.authorize(&headers).unwrap_err();
        assert_eq!(refused.code, case.expected_code, "{}", case.name);
    }
}

#[tokio::test]
async fn authorized_rest_and_web_socket_requests_negotiate_through_the_same_guard() {
    let token = DaemonBearerToken::new("b".repeat(64)).unwrap();
    let guard = guard(&token);
    let headers = headers(Some(EXPECTED_HOST), None, &Authorization::Valid, &token);
    let response = guard
        .intercept(&headers, "security.authorized", async {
            let mut response = Response::new(DaemonWireBody::empty());
            *response.status_mut() = StatusCode::NO_CONTENT;
            Ok(response)
        })
        .await;
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert!(body_bytes(response.into_body()).await.is_empty());
    assert_eq!(guard.authorize(&headers).unwrap(), ProtocolVersion::CURRENT);
}

#[cfg(unix)]
#[test]
fn registry_and_credential_reads_refuse_a_link_in_their_place() {
    use trail_daemon::infrastructure::{DaemonRegistryStore, DaemonStatePaths, DaemonTokenStore};
    use trail_host::DaemonSecureFile;

    let root = tempfile::tempdir().unwrap();
    let paths = DaemonStatePaths::new(root.path());
    DaemonSecureFile::prepare_directory(&paths.credentials_directory()).unwrap();
    DaemonSecureFile::prepare_directory(&paths.runtime_directory()).unwrap();
    let attacker_file = root.path().join("attacker-state");
    DaemonSecureFile::write_atomically("d".repeat(64).as_bytes(), &attacker_file).unwrap();
    let token_path = paths.token_path("security-symlink").unwrap();
    std::os::unix::fs::symlink(&attacker_file, &token_path).unwrap();
    std::os::unix::fs::symlink(&attacker_file, paths.registry_path()).unwrap();

    assert!(DaemonTokenStore::new(token_path).read().is_err());
    assert!(DaemonRegistryStore::new(paths).read().is_err());
}
