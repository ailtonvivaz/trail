use std::sync::Arc;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use super::remote_ax_fixture::RemoteAxFixture;
use crate::testing::{AxpResponseEncoder, FakeByteTransport, handshake_script};
use crate::*;

/// First recorded answer of the phone that `accepts`, as the wire bytes it sent.
fn recorded(accepts: impl Fn(&AxpTranslatorResponse) -> bool) -> Vec<u8> {
    let fixture = RemoteAxFixture::settings_accessibility();
    for entry in fixture.entries("rx") {
        let bytes = fixture.bytes(entry);
        let messages = DtxStreamDecoder::new().feed(&bytes).unwrap();
        let Some(message) = messages.first() else { continue };
        if message.selector().as_deref() != Some("processDataFromRemoteDevice:") {
            continue;
        }
        let response = message.arguments.first().and_then(|argument| AxpCodec::decode_remote_payload(argument));
        if response.is_some_and(|response| accepts(&response)) {
            return bytes;
        }
    }
    panic!("the fixture has no such answer");
}

fn recorded_answer(kind: AxpRequestType) -> Vec<u8> {
    recorded(|response| {
        response.request_type == kind.raw_value()
            && response.notification == 0
            && response.result.value_for_string_key("treeDump").is_none()
    })
}

fn transport(answering: Option<AxpRequestType>) -> Arc<FakeByteTransport> {
    let answer = answering.map(recorded_answer);
    FakeByteTransport::new(move |message| {
        if let Some(reply) = handshake_script(message) {
            return reply;
        }
        match &answer {
            Some(answer) if message.selector().as_deref() == Some("processDataFromHost:") => vec![answer.clone()],
            _ => Vec::new(),
        }
    })
}

async fn open(transport: Arc<FakeByteTransport>, request_timeout: Duration) -> RemoteAxClient {
    RemoteAxClient::open(transport, request_timeout, RemoteAxClient::HANDSHAKE_TIMEOUT).await.unwrap()
}

fn attributes_request() -> AxpTranslatorRequest {
    AxpTranslatorRequest::attributes(AxpTranslationObject { pid: 1, object_id: 2, is_application_element: false })
}

const DEFAULT: Duration = RemoteAxClient::DEFAULT_REQUEST_TIMEOUT;

#[tokio::test]
async fn handshake_answers_host_api_version_and_turns_accessibility_on() {
    let transport = transport(None);
    let client = open(transport.clone(), DEFAULT).await;
    assert_eq!(client.device_api_version(), Some(26));
    assert_eq!(
        transport.selectors()[..3],
        ["_notifyOfPublishedCapabilities:", "deviceAPIVersion", "clientNeedsAccessibility:"]
    );
    let result = transport.written().into_iter().find(|message| message.kind == DtxMessage::RESULT).unwrap();
    assert_eq!(result.identifier, 100);
    assert_eq!(KeyedArchive::decode(&result.payload).unwrap(), KeyedArchiveValue::Integer(7));
    client.close().await;
}

#[tokio::test]
async fn handshake_fails_when_the_phone_stays_silent() {
    let transport = FakeByteTransport::silent();
    let outcome = RemoteAxClient::open(transport.clone(), DEFAULT, Duration::from_millis(100)).await;
    assert!(outcome.is_err());
    assert!(transport.is_closed());
}

#[tokio::test]
async fn a_request_is_matched_to_its_answer_by_type() {
    let client = open(transport(Some(AxpRequestType::Attributes)), DEFAULT).await;
    let response = client.request(attributes_request()).await.unwrap();
    assert_eq!(response.request_type, AxpRequestType::Attributes.raw_value());
    client.close().await;
}

#[tokio::test]
async fn requests_are_serial() {
    let client = open(transport(Some(AxpRequestType::Attributes)), DEFAULT).await;
    let responses = tokio::join!(
        client.request(attributes_request()),
        client.request(attributes_request()),
        client.request(attributes_request()),
        client.request(attributes_request()),
    );
    assert!(responses.0.is_ok() && responses.1.is_ok() && responses.2.is_ok() && responses.3.is_ok());
    client.close().await;
}

/// A phone that answers the first `answered` requests, each with its number.
fn numbering(answered: u32) -> Arc<FakeByteTransport> {
    let received = AtomicU32::new(0);
    FakeByteTransport::new(move |message| {
        if let Some(reply) = handshake_script(message) {
            return reply;
        }
        if message.selector().as_deref() != Some("processDataFromHost:") {
            return Vec::new();
        }
        let number = received.fetch_add(1, Ordering::SeqCst);
        if number >= answered {
            return Vec::new();
        }
        let kind = AxpRequestType::Attributes.raw_value();
        vec![AxpResponseEncoder::wire(300 + number, kind, 0, None, &KeyedArchiveValue::Integer(number.into()))]
    })
}

#[tokio::test(start_paused = true)]
async fn requests_sent_together_are_answered_in_their_order_without_waiting_for_each_other() {
    let transport = numbering(3);
    let client = open(transport.clone(), DEFAULT).await;
    let step = Duration::from_secs(2);
    transport.answer_in_steps(step);
    let started = tokio::time::Instant::now();
    let mut answers = client.request_all(vec![attributes_request(); 3]);
    for number in 0..3 {
        let answer = answers.next().await.unwrap().unwrap();
        assert_eq!((answer.result, started.elapsed()), (KeyedArchiveValue::Integer(number), step));
    }
    assert_eq!(answers.next().await, Ok(None));
    client.close().await;
}

#[tokio::test(start_paused = true)]
async fn an_answer_that_does_not_come_ends_the_requests_sent_together_and_the_client() {
    let transport = numbering(1);
    let client = open(transport.clone(), DEFAULT).await;
    let mut answers = client.request_all(vec![attributes_request(); 3]);
    assert_eq!(answers.next().await.unwrap().unwrap().result, KeyedArchiveValue::Integer(0));
    let request_type = AxpRequestType::Attributes.raw_value();
    assert_eq!(answers.next().await, Err(RemoteAxError::Timeout { request_type }));
    assert_eq!(answers.next().await, Ok(None));
    assert!(!client.is_usable() && transport.is_closed());
}

#[tokio::test]
async fn a_silent_phone_times_out_and_poisons_the_client() {
    let transport = transport(None);
    let client = open(transport.clone(), Duration::from_millis(100)).await;
    assert_eq!(
        client.request(attributes_request()).await,
        Err(RemoteAxError::Timeout { request_type: AxpRequestType::Attributes.raw_value() })
    );
    assert!(client.request(attributes_request()).await.is_err());
    assert!(transport.is_closed());
    assert!(!client.is_usable());
}

#[tokio::test]
async fn a_push_is_a_signal_without_content() {
    let transport = transport(None);
    let client = open(transport.clone(), DEFAULT).await;
    let mut pushes = client.pushes().unwrap();
    transport.push(recorded(|response| response.result.value_for_string_key("treeDump").is_some()));
    assert!(pushes.next().await.is_some());
    client.close().await;
}

#[tokio::test]
async fn the_peer_closing_fails_the_request_in_flight() {
    let transport = transport(None);
    let client = open(transport.clone(), Duration::from_secs(5)).await;
    let peer = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(50)).await;
        transport.end_from_peer();
    });
    assert_eq!(client.request(attributes_request()).await, Err(RemoteAxError::Closed("peer closed".into())));
    peer.await.unwrap();
}

#[tokio::test]
async fn closing_tells_the_phone_accessibility_is_no_longer_needed() {
    let transport = transport(None);
    let client = open(transport.clone(), DEFAULT).await;
    client.close().await;
    client.close().await;
    assert_eq!(transport.selectors().iter().filter(|selector| *selector == "clientNeedsAccessibility:").count(), 2);
    let last = transport.written().pop().unwrap();
    assert_eq!(KeyedArchive::decode(&last.arguments[0]).unwrap(), KeyedArchiveValue::Bool(false));
    assert!(transport.is_closed());
}
