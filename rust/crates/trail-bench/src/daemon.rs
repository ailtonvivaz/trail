//! Black-box workloads: only the registry, the public protocol and process lifetime.

use crate::samples::Samples;
use futures_util::{SinkExt, StreamExt};
use serde_json::json;
use std::path::Path;
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::process::Command;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use trail_conformance::endpoint::Endpoint;
use trail_conformance::http::{Connection, PROTOCOL_VERSION, Request};

/// How long a daemon may take to answer, or to leave.
const PATIENCE: Duration = Duration::from_secs(30);

pub async fn start(traild: &Path, samples: usize) -> Result<(), String> {
    let mut ready = Samples::default();
    let mut stopped = Samples::default();
    for index in 0..samples {
        let home = std::env::temp_dir().join(format!("trail-bench-{}-{index}", std::process::id()));
        std::fs::create_dir_all(&home).map_err(|error| error.to_string())?;
        let began = Instant::now();
        let mut daemon = Command::new(traild)
            .env("TRAIL_HOME", &home)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|error| format!("{}: {error}", traild.display()))?;
        let answered = async {
            loop {
                if let Ok(endpoint) = Endpoint::in_home(&home)
                    && let Ok(mut connection) = Connection::open(&endpoint).await
                    && let Ok(response) = connection.send(&Request::authorized("GET", "/v0/health", &endpoint)).await
                    && response.status == 200
                {
                    break (endpoint, connection);
                }
                tokio::time::sleep(Duration::from_micros(200)).await;
            }
        };
        let (endpoint, mut connection) = tokio::time::timeout(PATIENCE, answered)
            .await
            .map_err(|_| format!("{} did not answer within {PATIENCE:?}", traild.display()))?;
        ready.push(began.elapsed());
        let began = Instant::now();
        let shutdown =
            Request::authorized("POST", "/v0/daemon/shutdown", &endpoint).header("X-Trail-Shutdown-Intent", "stop");
        connection.send(&shutdown).await?;
        tokio::time::timeout(PATIENCE, daemon.wait())
            .await
            .map_err(|_| format!("{} did not stop within {PATIENCE:?}", traild.display()))?
            .map_err(|error| error.to_string())?;
        stopped.push(began.elapsed());
        std::fs::remove_dir_all(&home).map_err(|error| error.to_string())?;
    }
    ready.report("start", 0, "ready");
    stopped.report("stop", 0, "stopped");
    Ok(())
}

pub async fn rest(home: &Path, samples: usize, path: &str) -> Result<(), String> {
    let endpoint = Endpoint::in_home(home)?;
    let mut connection = Connection::open(&endpoint).await?;
    let request = Request::authorized("GET", path, &endpoint);
    let mut measured = Samples::default();
    let mut bytes = 0;
    for index in 0..samples + 50 {
        let began = Instant::now();
        let response = connection.send(&request).await?;
        let elapsed = began.elapsed();
        if response.status != 200 {
            return Err(format!("{path} answered {}", response.status));
        }
        bytes = response.body.len();
        if index >= 50 {
            measured.push(elapsed);
        }
    }
    measured.report(&format!("GET {path}"), 0, &format!("{bytes} bytes"));
    Ok(())
}

/// One operation with a JSON body. Each `{uuid}` of the body is a new one in every request, for the
/// operations that take the id of the call.
pub async fn post(home: &Path, samples: usize, path: &str, body: &str) -> Result<(), String> {
    let endpoint = Endpoint::in_home(home)?;
    let mut connection = Connection::open(&endpoint).await?;
    let mut measured = Samples::default();
    let mut bytes = 0;
    for index in 0..samples + 3 {
        let body = body.replace("{uuid}", &uuid::Uuid::new_v4().to_string());
        let request = Request::authorized("POST", path, &endpoint).json(body.as_bytes());
        let began = Instant::now();
        let response = connection.send(&request).await?;
        let elapsed = began.elapsed();
        if response.status != 200 {
            let answer = String::from_utf8_lossy(&response.body);
            return Err(format!("{path} answered {}: {answer}", response.status));
        }
        bytes = response.body.len();
        if index >= 3 {
            measured.push(elapsed);
        }
    }
    measured.report(&format!("POST {path}"), 0, &format!("{bytes} bytes"));
    Ok(())
}

pub async fn ping(home: &Path, samples: usize) -> Result<(), String> {
    let endpoint = Endpoint::in_home(home)?;
    let mut request =
        format!("ws://{}/v0/observations", endpoint.host()).into_client_request().map_err(|error| error.to_string())?;
    let headers = request.headers_mut();
    headers.insert("authorization", format!("Bearer {}", endpoint.token).parse().map_err(|_| "a malformed token")?);
    headers.insert("x-trail-protocol-version", PROTOCOL_VERSION.parse().map_err(|_| "a malformed version")?);
    let (mut socket, _) = tokio_tungstenite::connect_async(request).await.map_err(|error| error.to_string())?;
    // A hello has no answer of its own, so it goes out first and the welcome is read after it.
    let hello = json!({"type": "observe.hello", "client": {"kind": "test", "instanceId": "bench"}});
    socket.send(Message::text(hello.to_string())).await.map_err(|error| error.to_string())?;
    let mut say = async |message: Option<serde_json::Value>, expected: &str| -> Result<(), String> {
        if let Some(message) = message {
            socket.send(Message::text(message.to_string())).await.map_err(|error| error.to_string())?;
        }
        let answer = socket.next().await.ok_or("the channel closed")?.map_err(|error| error.to_string())?;
        let answer = answer.to_text().map_err(|error| error.to_string())?;
        if answer.contains(expected) { Ok(()) } else { Err(format!("expected {expected}, not {answer}")) }
    };
    say(None, "observe.welcome").await?;
    let mut measured = Samples::default();
    for index in 0..samples + 100 {
        let began = Instant::now();
        say(Some(json!({"type": "observe.ping", "id": index.to_string()})), "observe.pong").await?;
        if index >= 100 {
            measured.push(began.elapsed());
        }
    }
    measured.report("ping", 0, "pong");
    Ok(())
}

pub async fn cli(trail: &Path, samples: usize, arguments: &[&str]) -> Result<(), String> {
    let mut measured = Samples::default();
    // The first run may start the daemon.
    for index in 0..=samples {
        let began = Instant::now();
        let output = Command::new(trail).args(arguments).output().await.map_err(|error| error.to_string())?;
        let elapsed = began.elapsed();
        if !output.status.success() {
            return Err(format!("{}: {}", output.status, String::from_utf8_lossy(&output.stderr)));
        }
        if index > 0 {
            measured.push(elapsed);
        }
    }
    measured.report(&format!("trail {}", arguments.join(" ")), 0, "exit 0");
    Ok(())
}
