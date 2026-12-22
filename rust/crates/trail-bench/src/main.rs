//! Black-box workloads against a `traild`, the same for the Swift and the Rust daemon.
//!
//! The harness only uses the public surface: the registry and credential in the data folder,
//! REST and WebSocket on loopback, and process lifetime. It writes one JSON line per sample to
//! stdout and a summary line (p50/p95/p99, count) at the end, so raw data is always kept.
//!
//! Usage:
//!   trail-bench start   <traild> <samples>            spawn → registry + health ready, then shutdown
//!   trail-bench rest    <home> <samples> [path]       GET round trip on a warm keep-alive connection
//!   trail-bench ws-ping <home> <samples>              observe.ping → observe.pong on /v0/observations
//!   trail-bench cli     <trail> <traild> <home> <samples> <args...>   wall time of one CLI command

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

const PROTOCOL: &str = "0.5";

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("start") => start(Path::new(&args[1]), args[2].parse().unwrap_or(10)).await,
        Some("rest") => rest(Path::new(&args[1]), args[2].parse().unwrap_or(100), args.get(3).map(String::as_str).unwrap_or("/v0/health")).await,
        Some("ws-ping") => ws_ping(Path::new(&args[1]), args[2].parse().unwrap_or(1000)).await,
        Some("cli") => cli(&args[1], &args[2], Path::new(&args[3]), args[4].parse().unwrap_or(20), &args[5..]).await,
        _ => Err("usage: trail-bench start|rest|ws-ping|cli ...".into()),
    };
    if let Err(error) = result {
        eprintln!("trail-bench: {error}");
        std::process::exit(1);
    }
}

type Result<T> = std::result::Result<T, String>;

fn summary(workload: &str, unit: &str, mut samples: Vec<f64>) {
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let rank = |q: f64| -> f64 {
        if samples.is_empty() {
            return f64::NAN;
        }
        // Nearest rank, as the earlier host-portability spike reported.
        let index = ((q * samples.len() as f64).ceil() as usize).clamp(1, samples.len()) - 1;
        samples[index]
    };
    println!(
        "{}",
        json!({ "summary": workload, "unit": unit, "count": samples.len(),
                "p50": rank(0.50), "p95": rank(0.95), "p99": rank(0.99),
                "min": samples.first(), "max": samples.last() })
    );
}

struct Endpoint {
    port: u16,
    token: String,
}

fn endpoint(home: &Path) -> Result<Endpoint> {
    let runtime = home.join("runtime");
    let registry: Value = serde_json::from_slice(&std::fs::read(runtime.join("registry-v1.json")).map_err(|e| format!("registry: {e}"))?)
        .map_err(|e| format!("registry json: {e}"))?;
    let host = registry["canonicalHost"].as_str().ok_or("canonicalHost")?;
    let port = host.rsplit(':').next().and_then(|p| p.parse().ok()).ok_or("port")?;
    let token_path = runtime.join(registry["tokenRelativePath"].as_str().ok_or("tokenRelativePath")?);
    let token = std::fs::read_to_string(token_path).map_err(|e| format!("token: {e}"))?;
    Ok(Endpoint { port, token })
}

/// One keep-alive HTTP/1.1 connection; reads exactly one response per request.
struct Http {
    reader: BufReader<TcpStream>,
    port: u16,
    token: String,
}

impl Http {
    async fn connect(endpoint: &Endpoint) -> Result<Self> {
        let stream = TcpStream::connect(("127.0.0.1", endpoint.port)).await.map_err(|e| e.to_string())?;
        stream.set_nodelay(true).map_err(|e| e.to_string())?;
        Ok(Self { reader: BufReader::new(stream), port: endpoint.port, token: endpoint.token.clone() })
    }

    async fn request(&mut self, method: &str, path: &str, body: &[u8]) -> Result<(u16, Vec<u8>)> {
        let head = format!(
            "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nX-Trail-Protocol-Version: {PROTOCOL}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n",
            self.port,
            self.token,
            body.len()
        );
        let stream = self.reader.get_mut();
        stream.write_all(head.as_bytes()).await.map_err(|e| e.to_string())?;
        stream.write_all(body).await.map_err(|e| e.to_string())?;
        let mut status_line = String::new();
        self.reader.read_line(&mut status_line).await.map_err(|e| e.to_string())?;
        let status: u16 = status_line.split_whitespace().nth(1).and_then(|s| s.parse().ok()).ok_or_else(|| format!("bad status line {status_line:?}"))?;
        let mut length = None;
        let mut chunked = false;
        loop {
            let mut line = String::new();
            self.reader.read_line(&mut line).await.map_err(|e| e.to_string())?;
            let line = line.trim_end();
            if line.is_empty() {
                break;
            }
            let lower = line.to_ascii_lowercase();
            if let Some(v) = lower.strip_prefix("content-length:") {
                length = v.trim().parse::<usize>().ok();
            }
            if lower.starts_with("transfer-encoding:") && lower.contains("chunked") {
                chunked = true;
            }
        }
        let mut body = Vec::new();
        if chunked {
            loop {
                let mut size = String::new();
                self.reader.read_line(&mut size).await.map_err(|e| e.to_string())?;
                let n = usize::from_str_radix(size.trim(), 16).map_err(|e| e.to_string())?;
                let mut chunk = vec![0; n + 2];
                self.reader.read_exact(&mut chunk).await.map_err(|e| e.to_string())?;
                if n == 0 {
                    break;
                }
                body.extend_from_slice(&chunk[..n]);
            }
        } else if let Some(n) = length {
            body.resize(n, 0);
            self.reader.read_exact(&mut body).await.map_err(|e| e.to_string())?;
        }
        Ok((status, body))
    }
}

async fn start(traild: &Path, samples: usize) -> Result<()> {
    let mut values = Vec::new();
    for index in 0..samples {
        let home = std::env::temp_dir().join(format!("trail-bench-start-{}-{index}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).map_err(|e| e.to_string())?;
        let began = Instant::now();
        let mut child = tokio::process::Command::new(traild)
            .env("TRAIL_HOME", &home)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| e.to_string())?;
        let registry = home.join("runtime").join("registry-v1.json");
        let deadline = began + Duration::from_secs(30);
        let ready = loop {
            if Instant::now() > deadline {
                break None;
            }
            if registry.exists()
                && let Ok(endpoint) = endpoint(&home)
                && let Ok(mut http) = Http::connect(&endpoint).await
                && let Ok((200, _)) = http.request("GET", "/v0/health", b"").await
            {
                break Some((began.elapsed(), http));
            }
            tokio::time::sleep(Duration::from_micros(500)).await;
        };
        let Some((elapsed, mut http)) = ready else {
            let _ = child.kill().await;
            return Err(format!("{} did not become ready", traild.display()));
        };
        let ms = elapsed.as_secs_f64() * 1000.0;
        println!("{}", json!({ "workload": "start", "sample": index, "ms": ms }));
        values.push(ms);
        let _ = http.request("POST", "/v0/daemon/shutdown", b"").await;
        let exited = tokio::time::timeout(Duration::from_secs(15), child.wait()).await;
        if exited.is_err() {
            let _ = child.kill().await;
            eprintln!("sample {index}: daemon did not exit within 15 s after shutdown");
        }
        let _ = std::fs::remove_dir_all(&home);
    }
    summary("start", "ms", values);
    Ok(())
}

async fn rest(home: &Path, samples: usize, path: &str) -> Result<()> {
    let endpoint = endpoint(home)?;
    let mut http = Http::connect(&endpoint).await?;
    // Warm-up: connection, daemon caches and allocator.
    for _ in 0..50.min(samples) {
        http.request("GET", path, b"").await?;
    }
    let mut values = Vec::with_capacity(samples);
    for index in 0..samples {
        let began = Instant::now();
        let (status, _) = http.request("GET", path, b"").await?;
        let us = began.elapsed().as_secs_f64() * 1e6;
        if status != 200 {
            return Err(format!("{path} answered {status}"));
        }
        println!("{}", json!({ "workload": "rest", "path": path, "sample": index, "us": us }));
        values.push(us);
    }
    summary(&format!("rest {path}"), "us", values);
    Ok(())
}

async fn ws_ping(home: &Path, samples: usize) -> Result<()> {
    let endpoint = endpoint(home)?;
    let mut request = format!("ws://127.0.0.1:{}/v0/observations", endpoint.port).into_client_request().map_err(|e| e.to_string())?;
    let headers = request.headers_mut();
    headers.insert("Authorization", format!("Bearer {}", endpoint.token).parse().map_err(|_| "header")?);
    headers.insert("X-Trail-Protocol-Version", PROTOCOL.parse().map_err(|_| "header")?);
    let (mut socket, _) = tokio_tungstenite::connect_async(request).await.map_err(|e| format!("ws connect: {e}"))?;
    let welcome = socket.next().await.ok_or("no welcome")?.map_err(|e| e.to_string())?;
    if !welcome.to_text().unwrap_or("").contains("observe.welcome") {
        return Err("first message is not observe.welcome".into());
    }
    let hello = json!({ "type": "observe.hello", "version": { "major": 0, "minor": 5 }, "client": { "kind": "test", "instanceId": "bench" } });
    socket.send(Message::Text(hello.to_string().into())).await.map_err(|e| e.to_string())?;
    let mut values = Vec::with_capacity(samples);
    for index in 0..(samples + 100) {
        let id = format!("p{index}");
        let ping = json!({ "type": "observe.ping", "id": id }).to_string();
        let began = Instant::now();
        socket.send(Message::Text(ping.into())).await.map_err(|e| e.to_string())?;
        loop {
            let message = socket.next().await.ok_or("socket closed")?.map_err(|e| e.to_string())?;
            let text = message.to_text().unwrap_or("");
            if text.contains("observe.pong") && text.contains(&format!("\"{id}\"")) {
                break;
            }
        }
        let us = began.elapsed().as_secs_f64() * 1e6;
        if index >= 100 {
            println!("{}", json!({ "workload": "ws-ping", "sample": index - 100, "us": us }));
            values.push(us);
        }
    }
    let _ = socket.close(None).await;
    summary("ws-ping", "us", values);
    Ok(())
}

async fn cli(trail: &str, traild: &str, home: &Path, samples: usize, args: &[String]) -> Result<()> {
    let run = || {
        std::process::Command::new(trail)
            .args(args)
            .env("TRAIL_HOME", home)
            .env("TRAIL_DAEMON_EXECUTABLE", traild)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
    };
    // The first call may start the daemon; it is not part of the warm measurement.
    run().map_err(|e| e.to_string())?;
    let mut values = Vec::with_capacity(samples);
    for index in 0..samples {
        let began = Instant::now();
        let status = run().map_err(|e| e.to_string())?;
        let ms = began.elapsed().as_secs_f64() * 1000.0;
        if !status.success() {
            return Err(format!("cli exited {status}"));
        }
        println!("{}", json!({ "workload": "cli", "args": args, "sample": index, "ms": ms }));
        values.push(ms);
    }
    summary(&format!("cli {}", args.join(" ")), "ms", values);
    let _ = PathBuf::new();
    Ok(())
}
