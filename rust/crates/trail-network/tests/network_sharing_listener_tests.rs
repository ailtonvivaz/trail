//! The real listener on loopback. The servers it reaches and the DNS server are the test's own.

use std::net::SocketAddr;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, SystemTime};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::sync::mpsc;
use trail_network::{
    Nameserver, NetworkSharingDevice, NetworkSharingDeviceKind, NetworkSharingIssue, NetworkSharingListener,
    NetworkSharingListenerConfiguration, NetworkSharingService, NetworkSharingServiceConfiguration,
    NetworkSharingSettings, NetworkSharingStore, decode_name, encode_a_query, is_this_mac_only,
};
use trail_remote::{RemoteListenAddress, RemoteNetworkChanges};

const DEVICE_ID: &str = "share-test";
const ESTABLISHED: &str = "HTTP/1.1 200 Connection Established\r\n\r\n";

fn configuration() -> NetworkSharingListenerConfiguration {
    NetworkSharingListenerConfiguration {
        listen_addresses: Arc::new(|| vec![RemoteListenAddress::new("127.0.0.1", None)]),
        network_changes: Arc::new(|| Box::pin(futures_util::stream::empty()) as RemoteNetworkChanges),
        admits_server: Arc::new(|_| true),
        retry_delay: Duration::from_millis(10),
        change_debounce: Duration::ZERO,
        direct_dns_nameservers: Arc::new(Vec::new),
        ..NetworkSharingListenerConfiguration::default()
    }
}

fn service(directory: &std::path::Path, listener: NetworkSharingListenerConfiguration) -> Arc<NetworkSharingService> {
    let mut configuration = NetworkSharingServiceConfiguration::new(directory, NetworkSharingListener::new(listener));
    configuration.local_host_name = Arc::new(|| Some("ada-mac.local".to_owned()));
    NetworkSharingService::new(configuration)
}

async fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap().port()
}

/// The listener with a device already set up on loopback.
struct LoopbackSharing {
    _folder: tempfile::TempDir,
    service: Arc<NetworkSharingService>,
    port: u16,
}

impl LoopbackSharing {
    async fn start(domain: &str, listener: NetworkSharingListenerConfiguration) -> Self {
        let folder = tempfile::tempdir().unwrap();
        let directory = folder.path().join("network-sharing");
        // A port the system says is free now; the service takes the next one if that changed.
        let port = free_port().await;
        let device = NetworkSharingDevice {
            id: DEVICE_ID.to_owned(),
            code: "code".to_owned(),
            name: None,
            kind: NetworkSharingDeviceKind::Iphone,
            added_at: SystemTime::now(),
            host: "127.0.0.1".to_owned(),
            port,
            ip_address: Some("127.0.0.1".to_owned()),
            last_used_at: Some(SystemTime::now()),
        };
        let settings =
            NetworkSharingSettings { enabled: false, port, domains: vec![domain.to_owned()], devices: vec![device] };
        NetworkSharingStore::new(directory.clone()).save(&settings).unwrap();
        let service = service(&directory, listener);
        let port = service.set_enabled(true).await.unwrap().port;
        assert!(trail_host::OwnPort::contains(port));
        Self { _folder: folder, service, port }
    }

    async fn client(&self) -> TcpStream {
        TcpStream::connect(("127.0.0.1", self.port)).await.unwrap()
    }

    fn in_use(&self) -> bool {
        self.service.snapshot().unwrap().devices[0].in_use
    }
}

/// What arrives up to `end`; with `None`, all of it until the other side closes.
async fn receive(stream: &mut TcpStream, end: Option<&str>) -> String {
    let mut received = Vec::new();
    let mut chunk = [0_u8; 4096];
    loop {
        // A reset is a close too: the other side may drop what was not read yet.
        let count = stream.read(&mut chunk).await.unwrap_or(0);
        if count == 0 {
            break;
        }
        received.extend_from_slice(&chunk[..count]);
        if end.is_some_and(|end| received.ends_with(end.as_bytes())) {
            break;
        }
    }
    String::from_utf8_lossy(&received).into_owned()
}

async fn echo_server() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (mut reader, mut writer) = stream.split();
                tokio::io::copy(&mut reader, &mut writer).await
            });
        }
    });
    port
}

/// A local UDP DNS server answering a CNAME and an A record for every query.
async fn dns_server(address: [u8; 4]) -> (u16, Arc<Mutex<Vec<String>>>) {
    let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let port = socket.local_addr().unwrap().port();
    let names = Arc::new(Mutex::new(Vec::new()));
    let queried = names.clone();
    tokio::spawn(async move {
        let mut query = [0_u8; 512];
        while let Ok((count, peer)) = socket.recv_from(&mut query).await {
            let Ok((name, _)) = decode_name(&query[..count], 12) else { continue };
            let transaction = u16::from_be_bytes([query[0], query[1]]);
            queried.lock().unwrap_or_else(PoisonError::into_inner).push(name.clone());
            answer(&socket, peer, transaction, &name, address).await;
        }
    });
    (port, names)
}

async fn answer(socket: &UdpSocket, peer: SocketAddr, transaction: u16, name: &str, address: [u8; 4]) {
    let mut packet = encode_a_query(name, transaction).unwrap();
    packet[2] = 0x81;
    packet[3] = 0x80;
    packet[7] = 0x02;
    let mut target = Vec::new();
    for label in ["resolved", "example", "invalid"] {
        target.push(label.len() as u8);
        target.extend_from_slice(label.as_bytes());
    }
    target.push(0);
    packet.extend_from_slice(&[0xC0, 0x0C, 0x00, 0x05, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C]);
    packet.extend_from_slice(&(target.len() as u16).to_be_bytes());
    let target_offset = packet.len() as u16;
    packet.extend_from_slice(&target);
    packet.extend_from_slice(&(0xC000 | target_offset).to_be_bytes());
    packet.extend_from_slice(&[0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04]);
    packet.extend_from_slice(&address);
    socket.send_to(&packet, peer).await.unwrap();
}

fn resolving(port: u16) -> NetworkSharingListenerConfiguration {
    NetworkSharingListenerConfiguration {
        direct_dns_nameservers: Arc::new(move || vec![Nameserver { host: "127.0.0.1".to_owned(), port }]),
        ..configuration()
    }
}

#[tokio::test]
async fn bytes_pass_through_the_tunnel_as_they_are_and_removing_the_device_closes_it() {
    let echo = echo_server().await;
    let sharing = LoopbackSharing::start("127.0.0.1", configuration()).await;

    let mut client = sharing.client().await;
    client.write_all(format!("CONNECT 127.0.0.1:{echo} HTTP/1.1\r\n\r\nearly").as_bytes()).await.unwrap();
    assert_eq!(receive(&mut client, Some("early")).await, format!("{ESTABLISHED}early"));
    client.write_all(b"\x16later").await.unwrap();
    assert_eq!(receive(&mut client, Some("later")).await, "\u{16}later");

    sharing.service.remove_device(DEVICE_ID).unwrap();
    assert_eq!(receive(&mut client, None).await, "");
    sharing.service.stop_listening().await;
}

#[tokio::test]
async fn a_port_busy_at_boot_is_opened_once_it_is_free() {
    let blocker = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = blocker.local_addr().unwrap().port();
    let folder = tempfile::tempdir().unwrap();
    let directory = folder.path().join("network-sharing");
    let settings =
        NetworkSharingSettings { enabled: true, port, domains: vec!["example.com".to_owned()], devices: Vec::new() };
    NetworkSharingStore::new(directory.clone()).save(&settings).unwrap();
    let service = service(&directory, configuration());
    let mut changes = service.changes();
    service.restore().await;
    assert_eq!(service.snapshot().unwrap().issue, Some(NetworkSharingIssue::PortUnavailable));

    drop(blocker);
    while changes.next().await.is_some() {
        if service.snapshot().unwrap().listening() {
            break;
        }
    }
    assert_eq!(service.snapshot().unwrap().port, port);
    service.stop_listening().await;
}

#[tokio::test]
async fn a_tls_hello_is_closed_at_once_before_a_proxy_file_fetch() {
    let sharing = LoopbackSharing::start("127.0.0.1", configuration()).await;
    // The first byte alone, then a whole ClientHello, as iOS does before each file fetch.
    for hello in [&b"\x16"[..], b"\x16\x03\x01\x00\x05hello"] {
        let mut client = sharing.client().await;
        client.write_all(hello).await.unwrap();
        assert_eq!(receive(&mut client, None).await, "");
    }

    let mut client = sharing.client().await;
    let head = format!("GET /code HTTP/1.1\r\nHost: 127.0.0.1:{}\r\n\r\n", sharing.port);
    client.write_all(head.as_bytes()).await.unwrap();
    let response = receive(&mut client, None).await;
    assert!(response.contains("200 OK") && response.contains("FindProxyForURL"));
    sharing.service.stop_listening().await;
}

#[tokio::test]
async fn shared_domains_resolve_through_direct_udp_dns() {
    let echo = echo_server().await;
    let (dns, names) = dns_server([127, 0, 0, 1]).await;
    let sharing = LoopbackSharing::start("*.example.invalid", resolving(dns)).await;

    let mut client = sharing.client().await;
    let head = format!("CONNECT api.example.invalid:{echo} HTTP/1.1\r\n\r\nping");
    client.write_all(head.as_bytes()).await.unwrap();
    assert_eq!(receive(&mut client, Some("ping")).await, format!("{ESTABLISHED}ping"));
    assert_eq!(*names.lock().unwrap(), ["api.example.invalid"]);
    sharing.service.stop_listening().await;
}

#[tokio::test]
async fn a_server_resolved_by_direct_dns_is_still_checked_before_connecting() {
    let echo = echo_server().await;
    let (dns, names) = dns_server([127, 0, 0, 1]).await;
    let listener = NetworkSharingListenerConfiguration {
        admits_server: Arc::new(|address| !is_this_mac_only(address)),
        ..resolving(dns)
    };
    let sharing = LoopbackSharing::start("*.example.invalid", listener).await;

    let mut client = sharing.client().await;
    let head = format!("CONNECT api.example.invalid:{echo} HTTP/1.1\r\n\r\n");
    client.write_all(head.as_bytes()).await.unwrap();
    assert!(receive(&mut client, None).await.contains("403 Forbidden"));
    assert_eq!(*names.lock().unwrap(), ["api.example.invalid"]);
    sharing.service.stop_listening().await;
}

#[tokio::test]
async fn a_host_that_resolves_only_to_public_addresses_is_refused_and_not_in_use() {
    let echo = echo_server().await;
    let (dns, names) = dns_server([8, 8, 8, 8]).await;
    let sharing = LoopbackSharing::start("*.example.invalid", resolving(dns)).await;

    let mut client = sharing.client().await;
    let head = format!("CONNECT api.example.invalid:{echo} HTTP/1.1\r\n\r\n");
    client.write_all(head.as_bytes()).await.unwrap();
    assert!(receive(&mut client, None).await.starts_with("HTTP/1.1 502 Bad Gateway"));
    assert_eq!(*names.lock().unwrap(), ["api.example.invalid"]);
    assert!(!sharing.in_use());
    sharing.service.stop_listening().await;
}

#[tokio::test]
async fn a_device_is_in_use_once_a_relay_reaches_its_server_and_not_while_one_is_refused() {
    let echo = echo_server().await;
    let sharing = LoopbackSharing::start("127.0.0.1", configuration()).await;

    let mut refused = sharing.client().await;
    let head = format!("CONNECT other.test:{echo} HTTP/1.1\r\n\r\n");
    refused.write_all(head.as_bytes()).await.unwrap();
    assert!(receive(&mut refused, None).await.contains("403 Forbidden"));
    assert!(!sharing.in_use());

    let mut client = sharing.client().await;
    let head = format!("CONNECT 127.0.0.1:{echo} HTTP/1.1\r\n\r\nping");
    client.write_all(head.as_bytes()).await.unwrap();
    assert_eq!(receive(&mut client, Some("ping")).await, format!("{ESTABLISHED}ping"));
    assert!(sharing.in_use());
    sharing.service.stop_listening().await;
}

#[tokio::test]
async fn a_network_change_closes_active_relays() {
    let echo = echo_server().await;
    let (change, changes) = mpsc::unbounded_channel::<()>();
    let changes = Mutex::new(Some(changes));
    let listener = NetworkSharingListenerConfiguration {
        network_changes: Arc::new(move || {
            let receiver = changes.lock().unwrap_or_else(PoisonError::into_inner).take();
            Box::pin(futures_util::stream::unfold(receiver, |receiver| async move {
                let mut receiver = receiver?;
                receiver.recv().await.map(|()| ((), Some(receiver)))
            })) as RemoteNetworkChanges
        }),
        ..configuration()
    };
    let sharing = LoopbackSharing::start("127.0.0.1", listener).await;

    let mut client = sharing.client().await;
    let head = format!("CONNECT 127.0.0.1:{echo} HTTP/1.1\r\n\r\nready");
    client.write_all(head.as_bytes()).await.unwrap();
    assert_eq!(receive(&mut client, Some("ready")).await, format!("{ESTABLISHED}ready"));

    change.send(()).unwrap();
    assert_eq!(receive(&mut client, None).await, "");
    sharing.service.stop_listening().await;
}

#[test]
fn a_name_that_leads_to_this_mac_itself_is_refused() {
    for (address, is_own) in [
        ("127.0.0.1", true),
        ("::1", true),
        ("::ffff:127.0.0.1", true),
        ("169.254.1.1", true),
        ("fe80::1", true),
        ("0.0.0.0", true),
        ("10.0.0.4", false),
        ("2001:db8::1", false),
    ] {
        assert_eq!(is_this_mac_only(address), is_own, "{address}");
    }
}
