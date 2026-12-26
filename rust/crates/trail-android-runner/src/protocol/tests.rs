//! The private protocol against fixed vectors, the canonical YAML and hostile answers.

mod core;
mod pointer;
mod tools;

use serde::Serialize;
use trail_base::{DeviceId, DeviceNamespace, TrailError};
use trail_runtime::GenerationToken;

use super::{
    AndroidRunnerEnvelope, AndroidRunnerHandshakeClaims, AndroidRunnerHandshakeExpectation,
    AndroidRunnerPrivateProtocol as Protocol, AndroidRunnerPrivateProtocolError as ProtocolError,
    AndroidRunnerScreenGeometryPayload, AndroidRunnerScreenPixelSizePayload, AndroidRunnerScreenRectPayload,
    message_type,
};
use crate::error::{AndroidRunnerError, RunnerResult};

/// A response or request envelope of the current version.
fn body<P: Serialize>(kind: &str, request_id: Option<&str>, payload: P) -> Vec<u8> {
    sized_body(kind, request_id, payload, Protocol::MAXIMUM_CONTROL_FRAME_SIZE)
}

fn sized_body<P: Serialize>(kind: &str, request_id: Option<&str>, payload: P, maximum: usize) -> Vec<u8> {
    Protocol::encode(
        &AndroidRunnerEnvelope {
            version: Protocol::VERSION,
            kind: kind.to_owned(),
            request_id: request_id.map(str::to_owned),
            payload,
        },
        maximum,
    )
    .expect("encodable")
}

fn protocol_error<T: std::fmt::Debug>(result: RunnerResult<T>) -> ProtocolError {
    match result {
        Err(AndroidRunnerError::Protocol(error)) => error,
        other => panic!("expected a protocol error, got {other:?}"),
    }
}

fn trail_error<T: std::fmt::Debug>(result: RunnerResult<T>) -> TrailError {
    match result {
        Err(AndroidRunnerError::Trail(error)) => error,
        other => panic!("expected a Trail error, got {other:?}"),
    }
}

fn mismatch(field: &'static str) -> ProtocolError {
    ProtocolError::FieldMismatch { field }
}

fn secret() -> Vec<u8> {
    (0..32).collect()
}

const CHALLENGE: &str = "Y2hhbGxlbmdlLWJ5dGVzLTAxMjM0NTY3ODlhYmNkZWY=";

fn emulator() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_8_API_36").expect("device id")
}

fn token(device_id: DeviceId) -> GenerationToken {
    GenerationToken {
        daemon_boot_id: "daemon-boot-1".into(),
        device_id,
        boot_identity: "boot-1".into(),
        ordinal: 7,
        session_id: "session-1".into(),
    }
}

fn expectation_for(device_id: DeviceId) -> AndroidRunnerHandshakeExpectation {
    AndroidRunnerHandshakeExpectation::new("build-1", "generation-1", token(device_id), "nonce-1")
        .expect("valid expectation")
}

fn claims(expectation: &AndroidRunnerHandshakeExpectation) -> AndroidRunnerHandshakeClaims {
    let token = &expectation.generation_token;
    AndroidRunnerHandshakeClaims {
        product: AndroidRunnerHandshakeExpectation::PRODUCT.into(),
        platform: AndroidRunnerHandshakeExpectation::PLATFORM.into(),
        protocol_version: expectation.protocol_version,
        build_identity: expectation.build_identity.clone(),
        artifact_generation: expectation.artifact_generation.clone(),
        daemon_boot_id: token.daemon_boot_id.clone(),
        device_id: token.device_id.as_str().to_owned(),
        boot_identity: token.boot_identity.clone(),
        session_id: token.session_id.clone(),
        generation_ordinal: token.ordinal,
        runner_instance_id: "runner-1".into(),
        nonce: expectation.nonce.clone(),
        runner_challenge: CHALLENGE.into(),
    }
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> AndroidRunnerScreenRectPayload {
    AndroidRunnerScreenRectPayload { x, y, width, height }
}

fn geometry_payload() -> AndroidRunnerScreenGeometryPayload {
    AndroidRunnerScreenGeometryPayload {
        viewport_in_screen_points: rect(0.0, 0.0, 1080.0, 2400.0),
        pixel_size: Some(AndroidRunnerScreenPixelSizePayload { width: 1080, height: 2400 }),
        scale: 1.0,
        orientation: "portrait".into(),
        device_physical_orientation: None,
        surface_rotation: None,
        corner_radii: None,
    }
}

fn instance(kind: &str, request_id: &str) -> Vec<u8> {
    body(kind, Some(request_id), super::AndroidRunnerInstancePayload { runner_instance_id: "runner-1".into() })
}

fn error_body(request_id: &str, code: &str, message: &str, retryable: Option<bool>) -> Vec<u8> {
    body(
        message_type::ERROR,
        Some(request_id),
        super::AndroidRunnerErrorPayload {
            runner_instance_id: "runner-1".into(),
            code: code.into(),
            message: message.into(),
            retryable,
        },
    )
}

#[test]
fn a_number_the_runner_wrote_keeps_its_last_digit() {
    for text in ["30.476190476190474", "186.66666666666666", "98.66666666666667"] {
        let read: f64 = serde_json::from_str(text).unwrap();
        assert_eq!(serde_json::to_string(&read).unwrap(), text);
    }
}
