//! The WebSocket implementation against a loopback server.

use futures_util::{SinkExt as _, StreamExt as _};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

use super::*;

fn payload(size: usize, index: usize) -> Vec<u8> {
    let mut bytes = vec![0; size];
    for offset in (0..size).step_by(4_099) {
        bytes[offset] = (offset + index) as u8;
    }
    bytes
}

/// Sends one binary message of each size to the first client, then reads until it leaves.
async fn connect_to_server_sending(sizes: Vec<usize>) -> Arc<dyn ScreenStreamSocket> {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap().to_string();
    tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
        for (index, size) in sizes.into_iter().enumerate() {
            // A client that refuses a message hangs up while it is still being written.
            if socket.send(Message::binary(payload(size, index))).await.is_err() {
                return;
            }
        }
        while let Some(Ok(_)) = socket.next().await {}
    });
    let endpoint = DaemonEndpoint { canonical_host: address, ..endpoint(OLD_VERSION) };
    SystemScreenStreamSocketFactory
        .connect(&endpoint, ScreenStreamProtocol::RECONNECT_WINDOW_NANOSECONDS)
        .await
        .unwrap()
}

#[tokio::test]
async fn binary_messages_up_to_the_largest_valid_message_arrive_intact() {
    let largest = ScreenStreamBinaryLimits::MAXIMUM_MESSAGE_BYTES;
    assert_eq!(largest, 8_388_652);
    let sizes = [1_048_576, 1_048_577, largest];
    let socket = connect_to_server_sending(sizes.to_vec()).await;

    for (index, size) in sizes.into_iter().enumerate() {
        let ScreenStreamSocketMessage::Binary(data) = socket.receive().await.unwrap() else {
            panic!("expected a binary message for {size} bytes");
        };
        assert_eq!(data.len(), size);
        assert!(data[..] == payload(size, index)[..]);
    }
    socket.close().await;
}

#[tokio::test]
async fn a_message_above_the_codec_ceiling_is_a_non_retryable_protocol_error() {
    let socket = connect_to_server_sending(vec![ScreenStreamBinaryLimits::MAXIMUM_MESSAGE_BYTES + 1]).await;

    let error = socket.receive().await.unwrap_err();
    assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
    assert!(!error.retryable);
    socket.close().await;
}
