//! A plain HTTP/1.1 connection that sends exactly what it is told, wrong headers included, and
//! reads one response per request.

use crate::endpoint::Endpoint;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpStream;

pub const PROTOCOL_VERSION: &str = "0.10";

#[derive(Debug, Clone)]
pub struct Request {
    pub method: String,
    pub path: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Request {
    pub fn new(method: &str, path: &str) -> Self {
        Self { method: method.into(), path: path.into(), headers: Vec::new(), body: Vec::new() }
    }

    /// The headers of a well-behaved client.
    pub fn authorized(method: &str, path: &str, endpoint: &Endpoint) -> Self {
        Self::new(method, path)
            .header("Host", &endpoint.host())
            .header("Authorization", &format!("Bearer {}", endpoint.token))
            .header("X-Trail-Protocol-Version", PROTOCOL_VERSION)
    }

    pub fn header(mut self, name: &str, value: &str) -> Self {
        self.headers.push((name.into(), value.into()));
        self
    }

    pub fn json(mut self, body: &[u8]) -> Self {
        self.body = body.into();
        self.header("Content-Type", "application/json")
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Response {
    pub status: u16,
    /// Lowercase names, in the order received.
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Response {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(key, _)| key == name).map(|(_, value)| value.as_str())
    }
}

/// One keep-alive connection.
pub struct Connection(BufReader<TcpStream>);

impl Connection {
    pub async fn open(endpoint: &Endpoint) -> Result<Self, String> {
        let stream =
            TcpStream::connect(("127.0.0.1", endpoint.port)).await.map_err(|error| format!("connect: {error}"))?;
        stream.set_nodelay(true).map_err(|error| error.to_string())?;
        Ok(Self(BufReader::new(stream)))
    }

    pub async fn send(&mut self, request: &Request) -> Result<Response, String> {
        let mut head = format!("{} {} HTTP/1.1\r\n", request.method, request.path);
        for (name, value) in &request.headers {
            head.push_str(&format!("{name}: {value}\r\n"));
        }
        if !request.body.is_empty() || request.method != "GET" {
            head.push_str(&format!("Content-Length: {}\r\n", request.body.len()));
        }
        head.push_str("\r\n");
        let mut bytes = head.into_bytes();
        bytes.extend_from_slice(&request.body);
        self.0.get_mut().write_all(&bytes).await.map_err(|error| format!("write: {error}"))?;
        self.read(request.method == "HEAD").await
    }

    async fn line(&mut self) -> Result<String, String> {
        let mut line = String::new();
        match self.0.read_line(&mut line).await {
            Ok(0) => Err("the connection closed".into()),
            Ok(_) => Ok(line.trim_end().to_owned()),
            Err(error) => Err(format!("read: {error}")),
        }
    }

    async fn read(&mut self, no_body: bool) -> Result<Response, String> {
        let status_line = self.line().await?;
        let status = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|status| status.parse().ok())
            .ok_or_else(|| format!("not a status line: {status_line:?}"))?;
        let mut headers = Vec::new();
        loop {
            let line = self.line().await?;
            let Some((name, value)) = line.split_once(':') else { break };
            headers.push((name.trim().to_ascii_lowercase(), value.trim().to_owned()));
        }
        let mut response = Response { status, headers, body: Vec::new() };
        if no_body || status == 204 {
            return Ok(response);
        }
        if response.header("transfer-encoding").is_some_and(|value| value.contains("chunked")) {
            loop {
                let size = self.line().await?;
                let size = usize::from_str_radix(size.trim(), 16).map_err(|error| format!("chunk size: {error}"))?;
                let mut chunk = vec![0; size + 2];
                self.0.read_exact(&mut chunk).await.map_err(|error| format!("chunk: {error}"))?;
                if size == 0 {
                    break;
                }
                response.body.extend_from_slice(&chunk[..size]);
            }
        } else if let Some(length) = response.header("content-length").and_then(|value| value.parse().ok()) {
            response.body.resize(length, 0);
            self.0.read_exact(&mut response.body).await.map_err(|error| format!("body: {error}"))?;
        }
        Ok(response)
    }
}
