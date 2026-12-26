//! A daemon that answers from a closure on a loopback port of its own, and the client that
//! reaches it.

#![allow(dead_code)]

pub mod input;

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};
use trail_api::{ClientKind, ProtocolVersion};
use trail_client::installation::Notice;
use trail_client::lifecycle::{LoadedDaemonState, TrailClientDaemonLifecycle};
use trail_client::{
    DaemonEndpoint, DaemonStatus, RunningDaemon, TrailClient, TrailClientConfiguration, TrailClientResult,
};

/// What the daemon answers to one request: the status and the JSON body.
pub type Answer = (u16, Value);
type Route = Box<dyn Fn(&str, &Value) -> Option<Raw> + Send + Sync>;

pub struct Raw {
    pub status: u16,
    /// Besides the length. Every answer carries the protocol version, unless one of these names it.
    pub headers: Vec<(&'static str, String)>,
    pub body: Vec<u8>,
}

impl Raw {
    pub fn json(status: u16, value: &Value) -> Self {
        Self { status, headers: Vec::new(), body: value.to_string().into_bytes() }
    }
}

#[derive(Debug, Clone)]
pub struct Received {
    pub path: String,
    pub head: String,
    pub body: Value,
}

impl Received {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.head.lines().skip(1).find_map(|line| {
            let (key, value) = line.split_once(':')?;
            key.eq_ignore_ascii_case(name).then(|| value.trim())
        })
    }
}

pub struct FakeDaemon {
    host: String,
    received: Arc<Mutex<Vec<Received>>>,
}

impl FakeDaemon {
    pub async fn start(route: impl Fn(&str, &Value) -> Answer + Send + Sync + 'static) -> Self {
        Self::start_raw(move |path, body| {
            let (status, answer) = route(path, body);
            Some(Raw::json(status, &answer))
        })
        .await
    }

    /// Answers with any headers and bytes; `None` never answers.
    pub async fn start_raw(route: impl Fn(&str, &Value) -> Option<Raw> + Send + Sync + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let host = listener.local_addr().unwrap().to_string();
        let received: Arc<Mutex<Vec<Received>>> = Arc::default();
        let route: Arc<Route> = Arc::new(Box::new(route));
        let log = received.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(serve(stream, route.clone(), log.clone()));
            }
        });
        Self { host, received }
    }

    pub fn endpoint(&self) -> DaemonEndpoint {
        DaemonEndpoint {
            base_url: format!("http://{}", self.host),
            canonical_host: self.host.clone(),
            bearer_token: "secret".to_owned(),
            daemon_boot_id: "boot".to_owned(),
            process_id: 1,
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
        }
    }

    pub fn paths(&self) -> Vec<String> {
        self.received.lock().unwrap().iter().map(|request| request.path.clone()).collect()
    }

    pub fn bodies(&self, path: &str) -> Vec<Value> {
        let received = self.received.lock().unwrap();
        received.iter().filter(|request| request.path == path).map(|request| request.body.clone()).collect()
    }

    /// The requests to any path, in order.
    pub fn requests(&self) -> Vec<Received> {
        self.received.lock().unwrap().clone()
    }

    pub fn last_body(&self) -> Value {
        self.requests().pop().expect("a request").body
    }

    pub fn client(&self) -> (TrailClient, Arc<Lifecycle>) {
        let lifecycle = Arc::new(Lifecycle { host: self.host.clone(), calls: Mutex::default() });
        let configuration = TrailClientConfiguration::new(std::env::temp_dir().join("trail-facade-unused"), None);
        let client = TrailClient::with_lifecycle(configuration, ClientKind::Cli, "cli-test", lifecycle.clone());
        (client, lifecycle)
    }
}

async fn serve(mut stream: TcpStream, route: Arc<Route>, log: Arc<Mutex<Vec<Received>>>) {
    let mut buffer = Vec::new();
    loop {
        let (head, body) = loop {
            if let Some(end) = buffer.windows(4).position(|window| window == b"\r\n\r\n") {
                let head = String::from_utf8_lossy(&buffer[..end]).into_owned();
                let length = head
                    .lines()
                    .find_map(|line| line.to_lowercase().strip_prefix("content-length:")?.trim().parse().ok())
                    .unwrap_or(0usize);
                if buffer.len() >= end + 4 + length {
                    let body = serde_json::from_slice(&buffer[end + 4..end + 4 + length]).unwrap_or(Value::Null);
                    buffer.drain(..end + 4 + length);
                    break (head, body);
                }
            }
            let mut chunk = [0; 4096];
            match stream.read(&mut chunk).await {
                Ok(0) | Err(_) => return,
                Ok(count) => buffer.extend_from_slice(&chunk[..count]),
            }
        };
        let path = head.split_whitespace().nth(1).unwrap_or_default().to_owned();
        let answer = route(&path, &body);
        log.lock().unwrap().push(Received { path, head, body });
        let Some(answer) = answer else { continue };
        let mut response = format!("HTTP/1.1 {} Status\r\nContent-Length: {}\r\n", answer.status, answer.body.len());
        if !answer.headers.iter().any(|(name, _)| *name == "X-Trail-Protocol-Version") {
            response.push_str(&format!("X-Trail-Protocol-Version: {}\r\n", ProtocolVersion::CURRENT));
        }
        for (name, value) in &answer.headers {
            response.push_str(&format!("{name}: {value}\r\n"));
        }
        response.push_str("\r\n");
        let mut response = response.into_bytes();
        response.extend_from_slice(&answer.body);
        if stream.write_all(&response).await.is_err() {
            return;
        }
    }
}

pub struct Lifecycle {
    host: String,
    calls: Mutex<Vec<&'static str>>,
}

impl Lifecycle {
    pub fn calls(&self) -> Vec<&'static str> {
        self.calls.lock().unwrap().clone()
    }

    fn state(&self) -> LoadedDaemonState {
        let registry = serde_json::from_value(json!({
            "schemaVersion": 1,
            "protocolVersion": ProtocolVersion::CURRENT,
            "pid": 1,
            "processStartIdentity": "darwin:1:100:1",
            "daemonBootId": "boot",
            "baseUrl": format!("http://{}", self.host),
            "canonicalHost": self.host,
            "tokenRelativePath": "credentials/boot.token",
            "createdAt": "2026-08-07T12:00:00Z",
            "readyAt": "2026-08-07T12:00:01Z",
        }))
        .unwrap();
        let endpoint = DaemonEndpoint {
            base_url: format!("http://{}", self.host),
            canonical_host: self.host.clone(),
            bearer_token: "secret".to_owned(),
            daemon_boot_id: "boot".to_owned(),
            process_id: 1,
            protocol_version: ProtocolVersion::CURRENT,
            client_name: None,
        };
        LoadedDaemonState { registry, endpoint, notice: None::<Notice> }
    }
}

#[async_trait]
impl TrailClientDaemonLifecycle for Lifecycle {
    async fn status(&self) -> DaemonStatus {
        DaemonStatus::Running(RunningDaemon {
            daemon_boot_id: "boot".to_owned(),
            process_id: 1,
            base_url: format!("http://{}", self.host),
            protocol_version: ProtocolVersion::CURRENT,
            product_version: None,
            executable: None,
        })
    }

    async fn ensure(&self) -> TrailClientResult<LoadedDaemonState> {
        self.calls.lock().unwrap().push("ensure");
        Ok(self.state())
    }

    async fn existing_endpoint(&self) -> TrailClientResult<Option<LoadedDaemonState>> {
        self.calls.lock().unwrap().push("existing");
        Ok(Some(self.state()))
    }
}

pub fn metadata() -> Value {
    json!({ "protocolVersion": ProtocolVersion::CURRENT, "correlationId": "corr-facade" })
}

pub fn device(id: &str, environment: &str, name: &str, state: &str) -> Value {
    json!({
        "deviceId": id,
        "reference": "d1",
        "platform": if id.starts_with("ios") { "ios" } else { "android" },
        "environment": environment,
        "name": name,
        "runtime": "iOS 27.2",
        "observedState": state,
        "sessionReadiness": "notProbed",
        "observedMonotonicNanoseconds": 45_000_000,
    })
}

/// The daemon's error envelope.
pub fn failure(code: &str, message: &str) -> Value {
    json!({
        "ok": false,
        "error": {
            "code": code,
            "message": message,
            "retryable": false,
            "correlationId": "corr-refused",
            "details": [],
            "causes": [],
        },
    })
}
