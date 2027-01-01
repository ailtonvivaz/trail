//! The REST side: admission, routing, decoding and errors of every operation.

use crate::Outcome;
use crate::compare::{differences, normalized};
use crate::contract::{Contract, MISSING_DEVICE};
use crate::endpoint::Endpoint;
use crate::http::{Connection, PROTOCOL_VERSION, Request, Response};
use futures_util::StreamExt;
use serde_json::{Value, json};
use std::time::{Duration, Instant};

/// Operations that act on this computer instead of a named device. They only get bodies that do
/// not decode.
const ACTS_ON_THE_HOST: [&str; 16] = [
    "/v0/adb-server-restarts",
    "/v0/daemon/shutdown",
    "/v0/daemon/retire",
    "/v0/physical-device-pairings",
    "/v0/physical-device-connections",
    "/v0/physical-device-disconnections",
    "/v0/device-wifi-connections",
    "/v0/platform-setup-jobs",
    "/v0/platform-setup-components/remove",
    "/v0/platform-setup-cancellations",
    "/v0/platform-setup-detections",
    "/v0/microphone-driver-changes",
    "/v0/network-sharing-changes",
    "/v0/remote-access-changes",
    "/v0/remote-pairing-sessions",
    "/v0/remote-nearby-pairings",
];

type Build = Box<dyn Fn(&Endpoint) -> Request>;

/// Every case, in order: name and how to build its request for one daemon.
fn cases(contract: &Contract) -> Vec<(String, Build)> {
    let mut cases: Vec<(String, Build)> = Vec::new();
    let mut add = |name: String, build: Build| cases.push((name, build));

    // Admission: which header is wrong decides the answer, and the first check that fails wins.
    let token = |endpoint: &Endpoint| format!("Bearer {}", endpoint.token);
    type Headers = Box<dyn Fn(&Endpoint) -> Vec<(&'static str, String)>>;
    let admission: Vec<(&str, Headers)> = vec![
        ("no headers but the host", Box::new(|e| vec![("Host", e.host())])),
        (
            "another host",
            Box::new(move |e| {
                vec![
                    ("Host", "localhost:1".into()),
                    ("Authorization", token(e)),
                    ("X-Trail-Protocol-Version", PROTOCOL_VERSION.into()),
                ]
            }),
        ),
        (
            "localhost by name",
            Box::new(move |e| {
                vec![
                    ("Host", format!("localhost:{}", e.port)),
                    ("Authorization", token(e)),
                    ("X-Trail-Protocol-Version", PROTOCOL_VERSION.into()),
                ]
            }),
        ),
        (
            "an origin",
            Box::new(move |e| {
                vec![
                    ("Host", e.host()),
                    ("Origin", "http://127.0.0.1".into()),
                    ("Authorization", token(e)),
                    ("X-Trail-Protocol-Version", PROTOCOL_VERSION.into()),
                ]
            }),
        ),
        ("an origin and no token", Box::new(|e| vec![("Host", e.host()), ("Origin", "null".into())])),
        (
            "a lowercase scheme",
            Box::new(|e| {
                vec![
                    ("Host", e.host()),
                    ("Authorization", format!("bearer {}", e.token)),
                    ("X-Trail-Protocol-Version", PROTOCOL_VERSION.into()),
                ]
            }),
        ),
        (
            "a short token",
            Box::new(|e| {
                vec![
                    ("Host", e.host()),
                    ("Authorization", format!("Bearer {}", &e.token[1..])),
                    ("X-Trail-Protocol-Version", PROTOCOL_VERSION.into()),
                ]
            }),
        ),
        (
            "another token",
            Box::new(|e| {
                vec![
                    ("Host", e.host()),
                    ("Authorization", format!("Bearer {}", "0".repeat(64))),
                    ("X-Trail-Protocol-Version", PROTOCOL_VERSION.into()),
                ]
            }),
        ),
        (
            "no token and a wrong version",
            Box::new(|e| vec![("Host", e.host()), ("X-Trail-Protocol-Version", "9.9".into())]),
        ),
        ("no version", Box::new(move |e| vec![("Host", e.host()), ("Authorization", token(e))])),
    ];
    for (name, headers) in admission {
        add(
            format!("admission: {name}"),
            Box::new(move |endpoint| {
                headers(endpoint)
                    .iter()
                    .fold(Request::new("GET", "/v0/health"), |request, (key, value)| request.header(key, value))
            }),
        );
    }
    for version in
        ["", "0", "0.", ".8", "0.8.0", "v0.8", "0.x", "0.11", "0.13", "1.0", "00.012", "0.65536", "-0.8", "٠.٨"]
    {
        add(
            format!("version {version:?}"),
            Box::new(move |endpoint| {
                Request::new("GET", "/v0/health")
                    .header("Host", &endpoint.host())
                    .header("Authorization", &format!("Bearer {}", endpoint.token))
                    .header("X-Trail-Protocol-Version", version)
            }),
        );
    }

    for (method, path) in [
        ("GET", "/"),
        ("GET", "/v0"),
        ("GET", "/v0/nothing"),
        ("GET", "/v1/health"),
        ("GET", "/v0/health/"),
        ("GET", "/v0//health"),
        ("GET", "/v0/health?verbose=1"),
        ("POST", "/v0/health"),
        ("DELETE", "/v0/devices"),
        ("GET", "/v0/device-starts"),
        ("HEAD", "/v0/health"),
        ("OPTIONS", "/v0/health"),
        ("GET", "/v0/observations"),
        ("GET", "/v0/platform-setup-licenses/nothing"),
    ] {
        add(format!("route: {method} {path}"), Box::new(move |endpoint| Request::authorized(method, path, endpoint)));
    }
    add(
        "route: an unknown path without a token".into(),
        Box::new(|endpoint| Request::new("GET", "/v0/nothing").header("Host", &endpoint.host())),
    );

    for operation in contract.operations() {
        let (method, path) = (operation.method.clone(), operation.path.clone());
        let label = move |what: &str| format!("{}: {what}", operation.id);
        if method == "GET" {
            if !path.contains('{') {
                add(label("read"), Box::new(move |endpoint| Request::authorized(&method, &path, endpoint)));
            }
            continue;
        }
        let Some(schema) = operation.body else { continue };
        let send = |body: Vec<u8>| -> Build {
            let (method, path) = (method.clone(), path.clone());
            Box::new(move |endpoint| Request::authorized(&method, &path, endpoint).json(&body))
        };
        add(label("not JSON"), send(b"not json".to_vec()));
        add(label("an array"), send(b"[]".to_vec()));
        if operation.body_required {
            add(label("an empty body"), send(Vec::new()));
        }
        if schema["required"].as_array().is_none_or(Vec::is_empty) || ACTS_ON_THE_HOST.contains(&path.as_str()) {
            continue;
        }
        add(label("no fields"), send(b"{}".to_vec()));
        if contract.requires(&schema, "deviceId") {
            let mut body = contract.minimal(&schema);
            add(label("a device that does not exist"), send(body.to_string().into_bytes()));
            body["deviceId"] = json!("no such device");
            add(label("a name nobody has"), send(body.to_string().into_bytes()));
            body["deviceId"] = json!(MISSING_DEVICE);
            body["surprise"] = json!(1);
            add(label("an unknown field"), send(body.to_string().into_bytes()));
            body["surprise"].take();
            body["deviceId"] = json!(7);
            add(label("a field of another type"), send(body.to_string().into_bytes()));
        }
    }
    cases
}

/// Asks both daemons every case whose name contains `filter`.
pub async fn compare(reference: &Endpoint, candidate: &Endpoint, filter: &str) -> Result<Vec<Outcome>, String> {
    let contract = Contract::load()?;
    let asked =
        cases(&contract).into_iter().filter(|(case, _)| case.contains(filter)).map(|(case, build)| async move {
            let began = Instant::now();
            let (left, right) = tokio::join!(ask(reference, build(reference)), ask(candidate, build(candidate)));
            let took = began.elapsed();
            let differences = match (left, right) {
                (Ok(left), Ok(right)) => differences(&described(&left), &described(&right)),
                (Err(left), Err(right)) if left == right => Vec::new(),
                (left, right) => vec![format!("{} != {}", summary(left), summary(right))],
            };
            Outcome { case, differences, took }
        });
    Ok(futures_util::stream::iter(asked).buffered(CASES_AT_ONCE).collect().await)
}

/// Cases do not depend on each other. Few enough at a time to leave the computer to its owner.
const CASES_AT_ONCE: usize = 16;

/// A connection per case: a daemon may close it after refusing a request.
async fn ask(endpoint: &Endpoint, request: Request) -> Result<Response, String> {
    let exchange = async { Connection::open(endpoint).await?.send(&request).await };
    tokio::time::timeout(Duration::from_secs(30), exchange)
        .await
        .unwrap_or_else(|_| Err("no answer within 30 s".into()))
}

fn summary(answer: Result<Response, String>) -> String {
    answer.map_or_else(|error| format!("({error})"), |response| format!("status {}", response.status))
}

/// The parts of a response a client can depend on.
fn described(response: &Response) -> Value {
    let body = serde_json::from_slice::<Value>(&response.body)
        .unwrap_or_else(|_| json!({ "bytes": String::from_utf8_lossy(&response.body) }));
    json!({
        "status": response.status,
        "contentType": response.header("content-type"),
        "protocol": response.header("x-trail-protocol-version"),
        "body": normalized(&body),
    })
}
