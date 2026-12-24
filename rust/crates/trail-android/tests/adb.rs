use std::net::SocketAddr;
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use trail_android::adb::*;

#[test]
fn a_request_is_its_length_as_four_lowercase_hex_digits_then_the_service() {
    assert_eq!(encode_request("host:version").unwrap(), b"000chost:version");
    assert!(encode_request("").is_err());
    assert!(encode_request(&"x".repeat(0x10000)).is_err());
}

#[test]
fn length_prefixes_accept_either_hex_case_and_reject_anything_else() {
    assert_eq!(decode_length(b"00ff"), Some(255));
    assert_eq!(decode_length(b"00FF"), Some(255));
    assert_eq!(decode_length(b"0x1f"), None);
    assert_eq!(decode_length(b"123"), None);
}

#[test]
fn payloads_split_across_reads_come_out_whole_and_an_empty_payload_is_one_update() {
    let mut decoder = LengthPrefixedDecoder::new();
    assert_eq!(decoder.feed(b"0005hello0000000").unwrap(), vec![b"hello".to_vec(), Vec::new()]);
    assert_eq!(decoder.buffered_byte_count(), 3);
    assert_eq!(decoder.feed(b"3abc").unwrap(), vec![b"abc".to_vec()]);
    assert_eq!(decoder.buffered_byte_count(), 0);
}

#[test]
fn a_corrupt_length_prefix_is_a_protocol_violation() {
    assert_eq!(
        LengthPrefixedDecoder::new().feed(b"zzzzhello"),
        Err(AdbServerError::ProtocolViolation { detail: "invalid length prefix".into() })
    );
}

// Lines as the adb server printed them for a moto g54.
#[test]
fn parses_usb_wifi_emulator_and_unauthorized_rows() {
    let entries = parse_device_list(
        "TESTSERIAL01             device usb:1245184X product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:55
192.0.2.116:43007   device product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:56
emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:43
TESTSERIAL01             unauthorized usb:1245184X transport_id:44",
    );
    assert_eq!(entries.len(), 4);
    assert_eq!(entries[0].serial, "TESTSERIAL01");
    assert_eq!(entries[0].state, AdbConnectionState::Device);
    assert_eq!(entries[0].transport_kind(), AdbTransportKind::Usb);
    assert_eq!(entries[0].model().as_deref(), Some("moto g54 5G"));
    assert_eq!(entries[0].transport_id(), Some("55"));
    assert_eq!(entries[0].product(), Some("cancunf_g_sysn"));
    assert_eq!(entries[1].transport_kind(), AdbTransportKind::NetworkAddress);
    assert_eq!(entries[2].transport_kind(), AdbTransportKind::Emulator);
    assert_eq!(entries[3].state, AdbConnectionState::Unauthorized);
    assert_eq!(entries[3].transport_kind(), AdbTransportKind::Usb);
}

// adb on Windows prints no `usb` attribute.
#[test]
fn a_phone_on_a_cable_is_usb_without_the_usb_attribute() {
    let entries = parse_device_list(
        "TESTSERIAL01             device product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:92
TESTSERIAL02             unauthorized transport_id:93
(no serial number)       device transport_id:94",
    );
    let kinds: Vec<_> = entries.iter().map(AdbDeviceEntry::transport_kind).collect();
    assert_eq!(kinds, [AdbTransportKind::Usb, AdbTransportKind::Usb, AdbTransportKind::Unknown]);
}

#[test]
fn a_multi_word_state_stays_whole_and_the_list_header_is_skipped() {
    let entries = parse_device_list(
        "List of devices attached
R58N1234 no permissions (missing udev rules? user is in the plugdev group); see [http://developer.android.com/tools/device.html] usb:1-1 transport_id:3
adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp offline transport_id:9",
    );
    assert_eq!(entries.len(), 2);
    let AdbConnectionState::NoPermissions(detail) = &entries[0].state else {
        panic!("expected NoPermissions, got {:?}", entries[0].state);
    };
    assert!(detail.starts_with("no permissions (missing udev rules?"));
    assert_eq!(entries[0].transport_kind(), AdbTransportKind::Usb);
    assert_eq!(entries[1].transport_kind(), AdbTransportKind::NetworkMdns);
    assert_eq!(entries[1].state, AdbConnectionState::Offline);
}

// The row adb printed for the moto g54 after its mDNS instance was renamed on a name conflict: read
// as serial `adb-TESTSERIAL01-aBcDeF` with the rest as state, the Wi-Fi route was never recognised.
#[test]
fn an_mdns_instance_renamed_with_a_space_keeps_its_whole_name_as_the_serial() {
    let entries = parse_device_list(
        "TESTSERIAL01             device usb:17825792X product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:1127
adb-TESTSERIAL01-aBcDeF (3)._adb-tls-connect._tcp device product:cancunf_g_sysn model:moto_g54_5G device:cancunf transport_id:1131",
    );
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[1].serial, "adb-TESTSERIAL01-aBcDeF (3)._adb-tls-connect._tcp");
    assert_eq!(entries[1].state, AdbConnectionState::Device);
    assert_eq!(entries[1].transport_kind(), AdbTransportKind::NetworkMdns);
    assert_eq!(entries[1].transport_id(), Some("1131"));
    assert_eq!(mdns_serial_number(&entries[1].serial).as_deref(), Some("TESTSERIAL01"));
    assert_eq!(entries[0].serial, "TESTSERIAL01");
}

#[test]
fn unknown_states_are_kept_verbatim() {
    let entries = parse_device_list("abc fastbootd transport_id:1");
    assert_eq!(entries[0].state, AdbConnectionState::Other("fastbootd".into()));
}

/// The server side of one scripted connection.
struct Peer {
    socket: TcpStream,
}

impl Peer {
    async fn request(&mut self) -> String {
        let mut prefix = [0u8; 4];
        self.socket.read_exact(&mut prefix).await.unwrap();
        let mut body = vec![0; decode_length(&prefix).unwrap()];
        self.socket.read_exact(&mut body).await.unwrap();
        String::from_utf8(body).unwrap()
    }

    async fn send(&mut self, text: &str) {
        self.socket.write_all(text.as_bytes()).await.unwrap();
    }
}

fn frame(text: &str) -> String {
    format!("{:04x}{text}", text.len())
}

/// Serves one connection with `script`; the socket closes when the script returns. The handle
/// reports a failed assertion inside the script.
async fn fake_server<F, Fut>(script: F) -> (AdbServerClient, SocketAddr, tokio::task::JoinHandle<()>)
where
    F: FnOnce(Peer) -> Fut + Send + 'static,
    Fut: Future<Output = ()> + Send,
{
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let task = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        script(Peer { socket }).await;
    });
    (AdbServerClient::new(address), address, task)
}

#[tokio::test]
async fn host_version_answers_okay_and_a_hex_payload() {
    let (client, _, server) = fake_server(|mut peer| async move {
        assert_eq!(peer.request().await, "host:version");
        peer.send(&format!("OKAY{}", frame("0029"))).await;
    })
    .await;
    assert_eq!(client.server_version().await, Ok(41));
    server.await.unwrap();
}

#[tokio::test]
async fn devices_l_answers_one_parsed_list() {
    let (client, _, server) = fake_server(|mut peer| async move {
        assert_eq!(peer.request().await, "host:devices-l");
        peer.send(&format!("OKAY{}", frame("emulator-5554 device transport_id:1\n"))).await;
    })
    .await;
    assert_eq!(client.devices().await.unwrap()[0].serial, "emulator-5554");
    server.await.unwrap();
}

#[tokio::test]
async fn fail_carries_the_servers_reason() {
    let (client, _, server) = fake_server(|mut peer| async move {
        peer.request().await;
        peer.send(&format!("FAIL{}", frame("device unauthorized."))).await;
    })
    .await;
    assert_eq!(
        client.shell("TES", "getprop").await,
        Err(AdbServerError::Failed { service: "host:transport:TES".into(), reason: "device unauthorized.".into() })
    );
    server.await.unwrap();
}

#[tokio::test]
async fn shell_binds_the_transport_then_streams_raw_output_until_the_device_closes() {
    let (client, _, server) = fake_server(|mut peer| async move {
        assert_eq!(peer.request().await, "host:transport:TESTSERIAL01");
        peer.send("OKAY").await;
        assert_eq!(peer.request().await, "shell:getprop ro.serialno");
        peer.send("OKAY").await;
        peer.send("TESTSE").await;
        peer.send("RIAL01\r\n").await;
    })
    .await;
    assert_eq!(client.shell("TESTSERIAL01", "getprop ro.serialno").await.unwrap(), b"TESTSERIAL01\r\n");
    server.await.unwrap();
}

#[tokio::test]
async fn shell_output_above_the_limit_fails_instead_of_growing() {
    let (client, _, server) = fake_server(|mut peer| async move {
        peer.request().await;
        peer.send("OKAY").await;
        peer.request().await;
        peer.send("OKAY").await;
        peer.send(&"x".repeat(64)).await;
    })
    .await;
    assert_eq!(
        client.shell_with("s", "c", 16, DEFAULT_TIMEOUT).await,
        Err(AdbServerError::OutputLimitExceeded { limit: 16 })
    );
    server.await.unwrap();
}

#[tokio::test]
async fn track_devices_yields_each_full_list_and_ends_when_the_server_goes_away() {
    let (client, _, server) = fake_server(|mut peer| async move {
        assert_eq!(peer.request().await, "host:track-devices-l");
        peer.send("OKAY").await;
        peer.send(&frame("TESTSERIAL01 unauthorized usb:1 transport_id:44\n")).await;
        let second = frame("TESTSERIAL01 device usb:1 model:moto_g54_5G transport_id:44\n");
        peer.send(&second[..7]).await;
        peer.send(&format!("{}{}", &second[7..], frame(""))).await;
    })
    .await;
    let mut updates = client.track_devices();
    let mut states = Vec::new();
    let error = loop {
        match updates.recv().await.expect("the stream should end with an error") {
            Ok(list) => states.push(list.into_iter().map(|entry| entry.state).collect::<Vec<_>>()),
            Err(error) => break error,
        }
    };
    assert_eq!(error, AdbServerError::Closed { service: "host:track-devices-l".into() });
    assert_eq!(states, vec![vec![AdbConnectionState::Unauthorized], vec![AdbConnectionState::Device], vec![]]);
    assert!(updates.recv().await.is_none());
    server.await.unwrap();
}

#[tokio::test]
async fn nothing_listening_is_server_unavailable() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    drop(listener);
    assert_eq!(
        AdbServerClient::new(address).server_version().await,
        Err(AdbServerError::ServerUnavailable { port: address.port() })
    );
}

#[tokio::test]
async fn a_silent_server_times_out_under_the_redacted_name() {
    for (service, label) in [("host:version", "host:version"), ("host:pair:347291:192.0.2.117:41789", "host:pair")] {
        let (client, _, server) = fake_server(|mut peer| async move {
            peer.request().await;
            tokio::time::sleep(Duration::from_secs(5)).await;
        })
        .await;
        assert_eq!(
            client.host_query_redacted(service, label, Duration::from_millis(100)).await,
            Err(AdbServerError::TimedOut { service: label.into() })
        );
        server.abort();
    }
}

#[tokio::test]
async fn a_second_status_before_the_message_is_skipped_and_errors_never_carry_the_secret() {
    let (client, _, server) = fake_server(|mut peer| async move {
        peer.request().await;
        peer.send(&format!("OKAYFAIL{}", frame("Failed: Wrong password"))).await;
    })
    .await;
    let message = client.host_query("host:pair:000000:192.0.2.117:41789").await.unwrap();
    assert_eq!(message, b"Failed: Wrong password");
    server.await.unwrap();

    let (client, _, server) = fake_server(|mut peer| async move {
        peer.request().await;
        peer.send(&format!("FAIL{}", frame("pairing is not available"))).await;
    })
    .await;
    let error = client
        .host_query_redacted("host:pair:347291:192.0.2.117:41789", "host:pair", DEFAULT_TIMEOUT)
        .await
        .unwrap_err();
    assert_eq!(
        error,
        AdbServerError::Failed { service: "host:pair".into(), reason: "pairing is not available".into() }
    );
    assert!(!format!("{error:?} {error}").contains("347291"));
    server.await.unwrap();
}
