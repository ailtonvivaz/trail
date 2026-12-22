//! The adb server's device list, followed over its smart socket.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};
use trail_android::adb_device_tracker::request;
use trail_android::{AdbSocket, AdbSocketConnecting, AndroidAdbDeviceTracker, Backoff, TrackerLog};
use trail_base::ContinuousRuntimeClock;

/// Hands out the server ends in order; a connection past the last one fails.
struct ScriptedConnector {
    sockets: Mutex<VecDeque<DuplexStream>>,
    connects: AtomicUsize,
}

#[async_trait]
impl AdbSocketConnecting for ScriptedConnector {
    async fn connect(&self, _host: &str, _port: u16) -> std::io::Result<Box<dyn AdbSocket>> {
        self.connects.fetch_add(1, Ordering::SeqCst);
        match self.sockets.lock().unwrap().pop_front() {
            Some(socket) => Ok(Box::new(socket)),
            None => Err(std::io::ErrorKind::ConnectionRefused.into()),
        }
    }
}

/// The server's end of one connection, with `status` and one block already written.
async fn server(status: &str, block: &str) -> (DuplexStream, DuplexStream) {
    let (client, mut server) = tokio::io::duplex(4_096);
    server.write_all(status.as_bytes()).await.unwrap();
    server.write_all(&request(block)).await.unwrap();
    (client, server)
}

fn tracker(sockets: impl IntoIterator<Item = DuplexStream>) -> (AndroidAdbDeviceTracker, Arc<ScriptedConnector>, Arc<Mutex<Vec<String>>>) {
    let connector = Arc::new(ScriptedConnector {
        sockets: Mutex::new(sockets.into_iter().collect()),
        connects: AtomicUsize::new(0),
    });
    let lines = Arc::new(Mutex::new(Vec::new()));
    let appended = lines.clone();
    let log: TrackerLog = Arc::new(move |line: &str| appended.lock().unwrap().push(line.to_owned()));
    let tracker = AndroidAdbDeviceTracker::with_connector(
        "127.0.0.1",
        5037,
        connector.clone(),
        Backoff { initial: Duration::from_millis(1), maximum: Duration::from_millis(2) },
        ContinuousRuntimeClock::shared(),
        log,
    );
    (tracker, connector, lines)
}

async fn wait_until(mut condition: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(10), async {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
}

#[test]
fn the_request_is_adbs_smart_socket_frame() {
    assert_eq!(request("host:track-devices-l"), b"0014host:track-devices-l");
}

#[test]
fn the_server_port_follows_the_environment_when_valid() {
    let port = |value: Option<&str>| {
        let environment: HashMap<String, String> = value
            .map(|value| ("ANDROID_ADB_SERVER_PORT".to_owned(), value.to_owned()))
            .into_iter()
            .collect();
        AndroidAdbDeviceTracker::server_port(&environment)
    };

    assert_eq!(port(None), 5037);
    assert_eq!(port(Some("5038")), 5038);
    assert_eq!(port(Some("nope")), 5037);
    assert_eq!(port(Some("70000")), 5037);
}

#[tokio::test]
async fn each_changed_list_signals_once_and_a_lost_server_is_reconnected() {
    let (first_client, mut first) = server("OKAY", "emulator-5554\toffline\n").await;
    let (second_client, mut second) = server("OKAY", "emulator-5554\tdevice\n").await;
    let (tracker, connector, lines) = tracker([first_client, second_client]);
    let mut changes = tracker.changes();
    let received = Arc::new(AtomicUsize::new(0));
    let counted = received.clone();
    let consumer = tokio::spawn(async move {
        while changes.next().await.is_some() {
            counted.fetch_add(1, Ordering::SeqCst);
        }
    });
    let count = || received.load(Ordering::SeqCst);

    // The first list of the first connection.
    wait_until(|| count() == 1).await;
    let mut written = vec![0; request("host:track-devices-l").len()];
    first.read_exact(&mut written).await.unwrap();
    assert_eq!(written, request("host:track-devices-l"));

    // The same list again is no change.
    first.write_all(&request("emulator-5554\toffline\n")).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(count(), 1);

    // The adb server goes away: one signal for the lost list, then one for the next server's first.
    drop(first);
    wait_until(|| count() >= 3).await;
    assert_eq!(connector.connects.load(Ordering::SeqCst), 2);
    assert!(lines.lock().unwrap().iter().any(|line| line.contains("closed the connection")));

    // A change on the new connection.
    second.write_all(&request("emulator-5554\tdevice\nemulator-5556\toffline\n")).await.unwrap();
    wait_until(|| count() >= 4).await;
    assert_eq!(count(), 4);
    consumer.abort();
}

#[tokio::test]
async fn a_refused_request_is_logged_with_adbs_reason_and_retried() {
    let (client, mut refused) = server("FAIL", "unknown host service").await;
    let (tracker, connector, lines) = tracker([client]);
    let mut changes = tracker.changes();
    let consumer = tokio::spawn(async move { while changes.next().await.is_some() {} });

    wait_until(|| lines.lock().unwrap().iter().any(|line| line.contains("unknown host service"))).await;
    // No server afterwards: the tracker keeps trying, it does not give up.
    wait_until(|| connector.connects.load(Ordering::SeqCst) >= 3).await;
    // The refused socket was closed: after the request the server reads the end.
    let mut written = Vec::new();
    refused.read_to_end(&mut written).await.unwrap();
    assert_eq!(written, request("host:track-devices-l"));
    consumer.abort();
}
