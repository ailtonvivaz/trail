mod support;

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use futures_util::{StreamExt, stream};
use reqwest::Url;
use support::{next_of, sha1_hex, temp_directory, write};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use trail_android_setup::*;

/// One server or network behavior; the default serves the whole range asked for.
#[derive(Clone, Copy, Default)]
struct Behavior {
    ignores_range: bool,
    drop_after: Option<usize>,
    status: Option<u16>,
    stall_after: Option<usize>,
}

struct FakeTransport {
    data: Vec<u8>,
    behaviors: Mutex<VecDeque<Behavior>>,
    ranges: Mutex<Vec<Option<i64>>>,
}

impl FakeTransport {
    fn new(data: &[u8], behaviors: &[Behavior]) -> Arc<Self> {
        Arc::new(Self {
            data: data.to_vec(),
            behaviors: Mutex::new(behaviors.iter().copied().collect()),
            ranges: Mutex::default(),
        })
    }

    fn ranges(&self) -> Vec<Option<i64>> {
        self.ranges.lock().unwrap().clone()
    }
}

#[async_trait]
impl PackageHttpTransport for FakeTransport {
    async fn open(&self, request: PackageRequest) -> Result<PackageResponse, AndroidPackageDownloadError> {
        self.ranges.lock().unwrap().push(request.range_start);
        let behavior = next_of(&self.behaviors);
        if let Some(status_code) = behavior.status {
            return Ok(PackageResponse { status_code, body: stream::empty().boxed() });
        }
        let start = request.range_start.filter(|_| !behavior.ignores_range);
        let status_code = if start.is_some() { 206 } else { 200 };
        let payload = &self.data[start.map_or(0, |start| usize::try_from(start).unwrap())..];
        let limit = behavior.drop_after.or(behavior.stall_after).unwrap_or(payload.len());
        let mut pieces: Vec<Result<Vec<u8>, AndroidPackageDownloadError>> =
            payload[..limit.min(payload.len())].chunks(1_000).map(|piece| Ok(piece.to_vec())).collect();
        if behavior.drop_after.is_some() {
            pieces.push(Err(AndroidPackageDownloadError::Network { detail: "lost".to_owned() }));
        }
        let body = stream::iter(pieces);
        let body = if behavior.stall_after.is_some() {
            body.chain(stream::pending()).boxed()
        } else {
            body.boxed()
        };
        Ok(PackageResponse { status_code, body })
    }
}

struct Fixture {
    _directory: tempfile::TempDir,
    partial: PathBuf,
    destination: PathBuf,
    data: Vec<u8>,
}

impl Fixture {
    fn new() -> Self {
        let directory = temp_directory();
        Self {
            partial: directory.path().join(".temp/trail-pkg-1.zip.part"),
            destination: directory.path().join("pkg-1.zip"),
            data: (0..100_000usize).map(|i| (i.wrapping_mul(31) + (i >> 8)) as u8).collect(),
            _directory: directory,
        }
    }

    fn request(&self) -> PackageDownload {
        PackageDownload {
            url: Url::parse("https://dl.google.com/android/repository/platform-tools_r1-macosx.zip").unwrap(),
            expected_size: self.data.len() as i64,
            expected_sha1: sha1_hex(&self.data),
            partial_path: self.partial.clone(),
            destination_path: self.destination.clone(),
        }
    }

    fn partial_size(&self) -> Option<u64> {
        std::fs::metadata(&self.partial).ok().map(|metadata| metadata.len())
    }

    async fn run(
        &self,
        transport: &Arc<FakeTransport>,
        request: PackageDownload,
    ) -> Result<PathBuf, AndroidPackageDownloadError> {
        AndroidPackageDownloader::new(transport.clone(), 4_000).download(&request, &|_, _| {}).await
    }
}

#[tokio::test]
async fn downloads_verifies_and_moves_the_file() {
    let fixture = Fixture::new();
    let transport = FakeTransport::new(&fixture.data, &[Behavior::default()]);
    let done = Mutex::new(Vec::new());
    let downloader = AndroidPackageDownloader::new(transport.clone(), 4_000);
    let path = downloader
        .download(&fixture.request(), &|bytes, _| done.lock().unwrap().push(bytes))
        .await
        .unwrap();
    assert_eq!(std::fs::read(path).unwrap(), fixture.data);
    assert_eq!(fixture.partial_size(), None);
    let done = done.into_inner().unwrap();
    assert!(done.is_sorted());
    assert_eq!(done.last(), Some(&100_000));
}

#[tokio::test]
async fn a_dropped_connection_keeps_the_partial_and_the_next_call_resumes() {
    let fixture = Fixture::new();
    let transport = FakeTransport::new(
        &fixture.data,
        &[Behavior { drop_after: Some(30_000), ..Behavior::default() }, Behavior::default()],
    );
    let error = fixture.run(&transport, fixture.request()).await.unwrap_err();
    assert_eq!(error.failure_class_name(), "network");
    assert_eq!(fixture.partial_size(), Some(30_000));

    let path = fixture.run(&transport, fixture.request()).await.unwrap();
    assert_eq!(transport.ranges(), [None, Some(30_000)]);
    assert_eq!(std::fs::read(path).unwrap(), fixture.data);
}

#[tokio::test]
async fn a_server_that_ignores_range_restarts_the_file() {
    let fixture = Fixture::new();
    write(&fixture.partial, &fixture.data[..30_000]);
    let transport = FakeTransport::new(&fixture.data, &[Behavior { ignores_range: true, ..Behavior::default() }]);
    let path = fixture.run(&transport, fixture.request()).await.unwrap();
    assert_eq!(transport.ranges(), [Some(30_000)]);
    assert_eq!(std::fs::read(path).unwrap(), fixture.data);
}

#[tokio::test]
async fn a_complete_partial_needs_no_request() {
    let fixture = Fixture::new();
    write(&fixture.partial, &fixture.data);
    let transport = FakeTransport::new(&fixture.data, &[Behavior::default()]);
    fixture.run(&transport, fixture.request()).await.unwrap();
    assert!(transport.ranges().is_empty());
}

#[tokio::test]
async fn a_partial_larger_than_the_package_is_deleted_and_the_download_restarts() {
    let fixture = Fixture::new();
    write(&fixture.partial, vec![0; fixture.data.len() + 10]);
    let transport = FakeTransport::new(&fixture.data, &[Behavior::default()]);
    let path = fixture.run(&transport, fixture.request()).await.unwrap();
    assert_eq!(transport.ranges(), [None]);
    assert_eq!(std::fs::read(path).unwrap(), fixture.data);
}

#[tokio::test]
async fn a_416_to_a_range_request_deletes_the_partial_and_restarts_from_zero() {
    let fixture = Fixture::new();
    write(&fixture.partial, &fixture.data[..30_000]);
    let transport = FakeTransport::new(
        &fixture.data,
        &[Behavior { status: Some(416), ..Behavior::default() }, Behavior::default()],
    );
    let path = fixture.run(&transport, fixture.request()).await.unwrap();
    assert_eq!(transport.ranges(), [Some(30_000), None]);
    assert_eq!(std::fs::read(path).unwrap(), fixture.data);
}

#[tokio::test]
async fn a_sha1_mismatch_is_an_integrity_failure_and_deletes_the_partial() {
    let fixture = Fixture::new();
    let transport = FakeTransport::new(&fixture.data, &[Behavior::default()]);
    let request = PackageDownload { expected_sha1: "0".repeat(40), ..fixture.request() };
    let error = fixture.run(&transport, request).await.unwrap_err();
    assert_eq!(error.failure_class_name(), "integrity");
    assert_eq!(fixture.partial_size(), None);
    assert!(!fixture.destination.exists());
}

#[tokio::test]
async fn more_bytes_than_expected_is_an_integrity_failure_and_deletes_the_partial() {
    let fixture = Fixture::new();
    let transport = FakeTransport::new(&fixture.data, &[Behavior::default()]);
    let request = PackageDownload { expected_size: 95_000, ..fixture.request() };
    let error = fixture.run(&transport, request).await.unwrap_err();
    assert_eq!(error.failure_class_name(), "integrity");
    assert_eq!(fixture.partial_size(), None);
}

#[tokio::test]
async fn http_500_is_a_server_failure() {
    let fixture = Fixture::new();
    let transport = FakeTransport::new(&fixture.data, &[Behavior { status: Some(500), ..Behavior::default() }]);
    let error = fixture.run(&transport, fixture.request()).await.unwrap_err();
    assert_eq!(error, AndroidPackageDownloadError::Server { status_code: 500 });
    assert_eq!(error.failure_class_name(), "server");
}

#[tokio::test]
async fn only_https_google_repository_urls_are_accepted() {
    let fixture = Fixture::new();
    let transport = FakeTransport::new(&fixture.data, &[Behavior::default()]);
    for url in [
        "http://dl.google.com/android/repository/a.zip",
        "https://example.com/android/repository/a.zip",
        "https://dl.google.com/other/a.zip",
        "https://dl.google.com.evil.example/android/repository/a.zip",
        "https://dl.google.com/android/repository/../secret.zip",
        // A user name before the host.
        concat!("https://user", "@", "dl.google.com/android/repository/a.zip"),
        "https://dl.google.com:8443/android/repository/a.zip",
    ] {
        let request = PackageDownload { url: Url::parse(url).unwrap(), ..fixture.request() };
        let error = fixture.run(&transport, request).await.unwrap_err();
        assert!(matches!(error, AndroidPackageDownloadError::RejectedUrl(_)), "{url}");
    }
    assert!(transport.ranges().is_empty());
}

#[tokio::test]
async fn cancellation_keeps_every_byte_received() {
    let fixture = Fixture::new();
    let transport =
        FakeTransport::new(&fixture.data, &[Behavior { stall_after: Some(21_000), ..Behavior::default() }]);
    let received = Arc::new(AtomicI64::new(0));
    let reached = Arc::new(tokio::sync::Notify::new());
    let (counter, signal) = (received.clone(), reached.clone());
    let request = fixture.request();
    let task = tokio::spawn(async move {
        let progress = move |bytes, _| {
            counter.store(bytes, Ordering::SeqCst);
            if bytes >= 21_000 {
                signal.notify_one();
            }
        };
        AndroidPackageDownloader::new(transport, 4_000).download(&request, &progress).await
    });
    reached.notified().await;
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    assert_eq!(fixture.partial_size(), Some(21_000));
}

/// A one-connection-at-a-time HTTP server on an ephemeral port.
async fn serve(response: &'static str) -> (String, tokio::task::JoinHandle<String>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/file", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let mut buffer = [0; 1024];
        while !request.windows(4).any(|window| window == b"\r\n\r\n") {
            let count = socket.read(&mut buffer).await.unwrap();
            request.extend_from_slice(&buffer[..count]);
        }
        socket.write_all(response.as_bytes()).await.unwrap();
        socket.shutdown().await.unwrap();
        String::from_utf8_lossy(&request).to_lowercase()
    });
    (url, server)
}

#[tokio::test]
async fn the_http_client_sends_the_range_and_streams_the_answer() {
    let (url, server) =
        serve("HTTP/1.1 206 Partial Content\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello").await;
    let request = PackageRequest { url: Url::parse(&url).unwrap(), range_start: Some(7) };
    let mut response = ReqwestTransport.open(request).await.unwrap();
    assert_eq!(response.status_code, 206);
    let mut body = Vec::new();
    while let Some(piece) = response.body.next().await {
        body.extend(piece.unwrap());
    }
    assert_eq!(body, b"hello");
    let sent = server.await.unwrap();
    assert!(sent.contains("range: bytes=7-"), "{sent}");
    assert!(sent.contains("accept-encoding: identity"), "{sent}");
}

#[tokio::test]
async fn a_body_cut_short_is_a_network_failure() {
    let (url, _server) = serve("HTTP/1.1 200 OK\r\nContent-Length: 50\r\nConnection: close\r\n\r\nhello").await;
    let request = PackageRequest { url: Url::parse(&url).unwrap(), range_start: None };
    let mut response = ReqwestTransport.open(request).await.unwrap();
    let mut failure = None;
    while let Some(piece) = response.body.next().await {
        failure = piece.err().or(failure);
    }
    assert_eq!(failure.map(|error| error.failure_class_name()), Some("network"));
}

#[tokio::test]
async fn a_repository_fetch_is_conditional_and_304_has_no_body() {
    let (url, server) = serve("HTTP/1.1 304 Not Modified\r\nConnection: close\r\n\r\n").await;
    let date = std::time::UNIX_EPOCH + std::time::Duration::from_secs(784_111_777);
    let response = ReqwestTransport.fetch(&url, Some(date)).await.unwrap();
    assert_eq!(response, RepositoryResponse { data: None, last_modified: Some(date) });
    let sent = server.await.unwrap();
    assert!(sent.contains("if-modified-since: sun, 06 nov 1994 08:49:37 gmt"), "{sent}");
}
