//! The remote listener over real sockets on loopback: the addresses it follows, its ceilings and
//! its deadlines.
use std::sync::Arc;
use std::time::Duration;

use tokio::io::AsyncWriteExt;
use tokio::net::TcpStream;
use trail_base::testing::FakeRuntimeClock;
use trail_daemon::transport::RemoteConnectionLimits;
use trail_remote::{RemoteListenAddress, RemoteListenAddresses, RemoteListenerControlling, Subnet};

use crate::remote_support;

use remote_support::{Fixture, Settings, closed, eventually, version};

/// Long enough for a close the listener decided on to reach this end of a loopback socket.
const CLOSE: Duration = Duration::from_secs(5);
/// Long enough to tell a connection the listener keeps from one it closes at once.
const KEPT: Duration = Duration::from_millis(500);

async fn open(fixture: &Fixture) -> TcpStream {
    TcpStream::connect(("127.0.0.1", fixture.port)).await.unwrap()
}

/// Whether a TCP connection to `host` opens; refused or unanswered is the answer no.
async fn connects(host: &str, port: u16) -> bool {
    matches!(tokio::time::timeout(Duration::from_secs(2), TcpStream::connect((host, port))).await, Ok(Ok(_)))
}

#[tokio::test]
async fn it_listens_on_the_chosen_addresses_only_and_follows_them_as_the_network_changes() {
    let fixture = Fixture::new().await;
    let port = fixture.port;
    let enabled = fixture.service.set_enabled(true).await.unwrap();
    assert!(enabled.listening);
    assert_eq!(enabled.addresses, ["127.0.0.1"]);
    assert_eq!(fixture.listener.bound_addresses().await, ["127.0.0.1"]);
    assert!(connects("127.0.0.1", port).await);
    // Not every interface: the Mac's own network address does not answer on that port.
    if let Some(network) = RemoteListenAddresses::current().first() {
        assert!(!connects(&network.address, port).await);
    }

    // The network goes: remote access stays on, listening nowhere.
    fixture.addresses.lock().unwrap().clear();
    fixture.listener.reconcile().await;
    assert!(!fixture.listener.is_listening().await);
    assert!(!connects("127.0.0.1", port).await);
    let waiting = fixture.service.snapshot(fixture.service.now()).await.unwrap();
    assert!(waiting.enabled);
    assert!(!waiting.listening);
    assert!(waiting.addresses.is_empty());

    // And comes back.
    fixture.addresses.lock().unwrap().push(RemoteListenAddress::new("127.0.0.1", None));
    fixture.listener.reconcile().await;
    assert_eq!(fixture.listener.bound_addresses().await, ["127.0.0.1"]);
    assert!(connects("127.0.0.1", port).await);
    fixture.shut_down().await;
}

#[tokio::test]
async fn turning_remote_access_on_with_no_local_network_waits_instead_of_failing() {
    let fixture = Fixture::with(Settings { addresses: Vec::new(), ..Settings::default() }).await;
    let snapshot = fixture.service.set_enabled(true).await.unwrap();
    assert!(snapshot.enabled);
    assert!(!snapshot.listening);
    fixture.shut_down().await;
}

#[tokio::test]
async fn connections_beyond_one_sources_ceiling_are_closed_and_a_place_comes_back() {
    // The clock never moves, so no deadline takes a connection away.
    let limits = RemoteConnectionLimits { maximum_connections_per_source: 2, ..RemoteConnectionLimits::default() };
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let fixture = Fixture::with(Settings { limits, clock, ..Settings::default() }).await;
    fixture.enable().await;
    let count = || fixture.listener.open_connection_count();

    // Two connections that never start TLS hold the source's two places.
    let first = open(&fixture).await;
    let second = open(&fixture).await;
    assert!(eventually(|| count() == 2).await);
    // The third is accepted by the kernel and closed by the listener before it reads a byte.
    let mut third = open(&fixture).await;
    assert!(closed(&mut third, CLOSE).await);
    assert_eq!(count(), 2);

    // One leaves and its place comes back.
    drop(first);
    assert!(eventually(|| count() == 1).await);
    let fourth = open(&fixture).await;
    assert!(eventually(|| count() == 2).await);
    drop((second, fourth));
    fixture.shut_down().await;
}

#[tokio::test]
async fn a_connection_silent_before_its_handshake_is_closed_at_the_deadline_and_gives_its_place_back() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let limits = RemoteConnectionLimits::default();
    let deadline = u64::try_from(limits.handshake_deadline.as_nanos()).unwrap();
    let fixture = Fixture::with(Settings { limits, clock: clock.clone(), ..Settings::default() }).await;
    fixture.enable().await;

    let mut silent = open(&fixture).await;
    clock.wait_for_sleep_until(deadline).await;
    clock.advance_to(deadline - 1);
    assert!(!closed(&mut silent, KEPT).await);
    clock.advance_to(deadline);
    assert!(closed(&mut silent, CLOSE).await);
    assert!(eventually(|| fixture.listener.open_connection_count() == 0).await);
    fixture.shut_down().await;
}

#[tokio::test]
async fn after_the_handshake_a_silent_connection_is_closed_and_one_that_sent_a_request_stays() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let limits = RemoteConnectionLimits::default();
    let deadline = u64::try_from(limits.first_request_deadline.as_nanos()).unwrap();
    let fixture = Fixture::with(Settings { limits, clock: clock.clone(), ..Settings::default() }).await;
    fixture.enable().await;

    // A pairing read is allowed unpaired, so the daemon reads it and answers.
    let mut talking = fixture.connect(None).await.unwrap();
    let body = r#"{"requestId":"req-x"}"#;
    let request = format!(
        "POST /v0/remote-pairing-reads HTTP/1.1\r\nHost: x\r\nX-Trail-Protocol-Version: {}\r\n\
         Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        version(),
        body.len()
    );
    talking.write_all(request.as_bytes()).await.unwrap();
    let mut answered = [0u8; 12];
    tokio::io::AsyncReadExt::read_exact(&mut talking, &mut answered).await.unwrap();
    assert!(answered.starts_with(b"HTTP/1.1 "));
    // The answered connection waits on no deadline of the listener's clock any more.
    assert!(eventually(|| clock.pending_sleeps() == 0).await);
    // Only the TLS handshake, then silence.
    let mut silent = fixture.connect(None).await.unwrap();

    clock.wait_for_sleep_until(deadline).await;
    clock.advance_to(deadline);
    assert!(closed(&mut silent, CLOSE).await);
    assert!(eventually(|| fixture.listener.open_connection_count() == 1).await);
    assert!(!closed(&mut talking, KEPT).await);
    fixture.shut_down().await;
}

#[tokio::test]
async fn bytes_do_not_extend_the_first_request_deadline() {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let limits = RemoteConnectionLimits::default();
    let deadline = u64::try_from(limits.first_request_deadline.as_nanos()).unwrap();
    let fixture = Fixture::with(Settings { limits, clock: clock.clone(), ..Settings::default() }).await;
    fixture.enable().await;

    let mut slow = fixture.connect(None).await.unwrap();
    clock.wait_for_sleep_until(deadline).await;
    // An HTTP parser skips leading blank lines; they must not count as a finished request.
    slow.write_all(b"\r\n\r\n").await.unwrap();
    for second in 1..deadline / 1_000_000_000 {
        slow.write_all(b"G").await.unwrap();
        clock.advance_to(second * 1_000_000_000);
    }
    slow.write_all(b"G").await.unwrap();
    clock.advance_to(deadline);
    assert!(closed(&mut slow, CLOSE).await);
    assert!(eventually(|| fixture.listener.open_connection_count() == 0).await);
    fixture.shut_down().await;
}

#[tokio::test]
async fn on_an_address_bound_to_a_subnet_a_source_outside_it_is_closed_before_a_byte_is_read() {
    let office = Subnet::new("192.0.2.180", "255.255.255.0").unwrap();
    let loopback = Subnet::new("127.0.0.1", "255.0.0.0").unwrap();
    let addresses = vec![RemoteListenAddress::new("127.0.0.1", Some(office))];
    let fixture = Fixture::with(Settings { addresses, ..Settings::default() }).await;
    assert!(fixture.service.set_enabled(true).await.unwrap().listening);

    // Loopback is not in 192.0.2.0/24: the listener closes the connection on its own.
    let mut outside = open(&fixture).await;
    assert!(closed(&mut outside, KEPT).await);
    assert_eq!(fixture.listener.open_connection_count(), 0);

    // The same address bound to a subnet that holds the source keeps the connection.
    *fixture.addresses.lock().unwrap() = vec![RemoteListenAddress::new("127.0.0.1", Some(loopback))];
    fixture.listener.reconcile().await;
    let mut inside = open(&fixture).await;
    assert!(!closed(&mut inside, KEPT).await);
    fixture.shut_down().await;
}
