use futures_util::{SinkExt, StreamExt};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;
use trail_react_native::{
    CdpTransport, CdpTransportClosed, CdpTransportError, MetroHttpFetching, ReqwestMetroHttp,
    WebSocketCdpTransport,
};

#[tokio::test]
async fn metro_requests_carry_no_origin() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let mut chunk = [0_u8; 1024];
        while !request.windows(4).any(|window| window == b"\r\n\r\n") {
            let read = socket.read(&mut chunk).await.unwrap();
            assert!(read > 0, "the request ended early");
            request.extend_from_slice(&chunk[..read]);
        }
        let answer = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
        socket.write_all(answer).await.unwrap();
        String::from_utf8(request).unwrap().to_ascii_lowercase()
    });
    let answer = ReqwestMetroHttp::default().get(&format!("http://127.0.0.1:{port}/status")).await;
    assert_eq!(answer.unwrap(), (b"ok".to_vec(), 200));
    let request = server.await.unwrap();
    assert!(request.starts_with("get /status "));
    assert!(!request.contains("origin:"));
}

// The handshake callback's error type is the library's.
#[allow(clippy::result_large_err)]
fn expect_origin(request: &Request, response: Response) -> Result<Response, ErrorResponse> {
    assert_eq!(request.headers().get("origin").unwrap(), "http://127.0.0.1:8081");
    Ok(response)
}

#[tokio::test]
async fn the_debugger_socket_sends_the_origin_and_reports_why_it_was_closed() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let mut socket = tokio_tungstenite::accept_hdr_async(socket, expect_origin).await.unwrap();
        let received = socket.next().await.unwrap().unwrap();
        socket.send(received).await.unwrap();
        let frame = CloseFrame { code: CloseCode::Normal, reason: "[NEW_DEBUGGER_OPENED]".into() };
        socket.send(Message::Close(Some(frame))).await.unwrap();
        // Reading on completes the closing handshake.
        while socket.next().await.is_some() {}
    });
    let transport = WebSocketCdpTransport::new(&format!("ws://127.0.0.1:{port}/debug"), "http://127.0.0.1:8081");
    transport.send("ping".into()).await.unwrap();
    assert_eq!(transport.receive().await.unwrap(), "ping");
    assert_eq!(
        transport.receive().await,
        Err(CdpTransportError::Closed(CdpTransportClosed { code: 1000, reason: "[NEW_DEBUGGER_OPENED]".into() }))
    );
    transport.close().await;
    drop(transport);
    server.await.unwrap();
}
