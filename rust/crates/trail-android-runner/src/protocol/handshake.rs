//! The Runner-first handshake: claims signed with the one-shot secret, then the host's proof.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::GenerationToken;

use super::{
    AndroidRunnerAcceptedPayload, AndroidRunnerEnvelope, AndroidRunnerHandshakeClaims, AndroidRunnerHandshakePayload,
    AndroidRunnerPrivateProtocol, AndroidRunnerPrivateProtocolError as ProtocolError, message_type,
};
use crate::canonical_json;
use crate::error::AndroidRunnerError;

/// The version of the private protocol, as it travels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AndroidRunnerProtocolVersion {
    pub major: u16,
    pub minor: u16,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidRunnerHandshakeExpectation {
    pub(crate) protocol_version: AndroidRunnerProtocolVersion,
    pub(crate) build_identity: String,
    pub(crate) artifact_generation: String,
    pub generation_token: GenerationToken,
    pub(crate) nonce: String,
}

impl AndroidRunnerHandshakeExpectation {
    pub(crate) const PRODUCT: &str = "app.vivaz.trail.runner";
    /// The Runner APK's own platform claim (`identity.platform`). One APK serves the emulator and
    /// physical devices, so this names the Runner build, not the device kind; which device the
    /// generation is for travels in the token's `deviceID`.
    pub(crate) const PLATFORM: &str = "android-emulator";

    pub fn new(
        build_identity: impl Into<String>,
        artifact_generation: impl Into<String>,
        generation_token: GenerationToken,
        nonce: impl Into<String>,
    ) -> TrailResult<Self> {
        Self::with_version(
            AndroidRunnerPrivateProtocol::VERSION,
            build_identity,
            artifact_generation,
            generation_token,
            nonce,
        )
    }

    pub fn with_version(
        protocol_version: AndroidRunnerProtocolVersion,
        build_identity: impl Into<String>,
        artifact_generation: impl Into<String>,
        generation_token: GenerationToken,
        nonce: impl Into<String>,
    ) -> TrailResult<Self> {
        let build_identity = build_identity.into();
        let artifact_generation = artifact_generation.into();
        let nonce = nonce.into();
        let bounded = AndroidRunnerPrivateProtocol::is_bounded_identity;
        let supported = protocol_version == AndroidRunnerPrivateProtocol::VERSION
            && matches!(
                generation_token.device_id.namespace(),
                DeviceNamespace::AndroidEmulator | DeviceNamespace::AndroidDevice
            )
            && bounded(&build_identity)
            && bounded(&artifact_generation)
            && bounded(&generation_token.daemon_boot_id)
            && bounded(generation_token.device_id.as_str())
            && bounded(&generation_token.boot_identity)
            && bounded(&generation_token.session_id)
            && generation_token.ordinal > 0
            && generation_token.ordinal <= i64::MAX as u64
            && bounded(&nonce);
        if !supported {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Android Runner handshake expectations are invalid or unsupported.",
            ));
        }
        Ok(Self { protocol_version, build_identity, artifact_generation, generation_token, nonce })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct AndroidValidatedRunnerHandshake {
    pub(crate) runner_instance_id: String,
    pub(crate) runner_challenge: String,
    pub(crate) generation_token: GenerationToken,
}

impl AndroidRunnerPrivateProtocol {
    /// A one-shot secret of 256 bits.
    pub fn make_secret() -> TrailResult<Vec<u8>> {
        random_bytes(Self::MINIMUM_SECRET_BYTES)
    }

    pub fn make_nonce() -> TrailResult<String> {
        Ok(STANDARD.encode(random_bytes(32)?))
    }

    #[cfg(test)]
    pub(crate) fn authentication(
        claims: &AndroidRunnerHandshakeClaims,
        secret: &[u8],
    ) -> Result<String, AndroidRunnerError> {
        if secret.len() < Self::MINIMUM_SECRET_BYTES {
            return Err(ProtocolError::InvalidSecret.into());
        }
        validate_identity_bounds(claims)?;
        Ok(STANDARD.encode(signature(claims, secret)?.finalize().into_bytes()))
    }

    pub(crate) fn validate_handshake(
        body: &[u8],
        expectation: &AndroidRunnerHandshakeExpectation,
        secret: &[u8],
    ) -> Result<AndroidValidatedRunnerHandshake, AndroidRunnerError> {
        let envelope: AndroidRunnerEnvelope<AndroidRunnerHandshakePayload> =
            Self::decode(body, Self::MAXIMUM_CONTROL_FRAME_SIZE)?;
        Self::require_exact_version(envelope.version, "envelope.version")?;
        if envelope.kind != message_type::HANDSHAKE {
            return Err(ProtocolError::UnexpectedMessage {
                expected: message_type::HANDSHAKE.to_owned(),
                actual: envelope.kind,
            }
            .into());
        }
        if envelope.request_id.is_some() {
            return Err(ProtocolError::RequestMismatch.into());
        }
        if secret.len() < Self::MINIMUM_SECRET_BYTES {
            return Err(ProtocolError::InvalidSecret.into());
        }

        let claims = envelope.payload.claims;
        validate_identity_bounds(&claims)?;
        let authentication = envelope.payload.authentication;
        if authentication.len() != Self::AUTHENTICATION_BASE64_BYTE_COUNT {
            return Err(ProtocolError::AuthenticationFailed.into());
        }
        let supplied =
            STANDARD.decode(&authentication).map_err(|_| AndroidRunnerError::from(ProtocolError::AuthenticationFailed))?;
        if supplied.len() != Self::AUTHENTICATION_BYTE_COUNT {
            return Err(ProtocolError::AuthenticationFailed.into());
        }
        // `verify_slice` compares in constant time.
        signature(&claims, secret)?
            .verify_slice(&supplied)
            .map_err(|_| AndroidRunnerError::from(ProtocolError::AuthenticationFailed))?;

        let token = &expectation.generation_token;
        let checks: [(bool, &'static str); 11] = [
            (claims.product == AndroidRunnerHandshakeExpectation::PRODUCT, "product"),
            (claims.platform == AndroidRunnerHandshakeExpectation::PLATFORM, "platform"),
            (claims.protocol_version == expectation.protocol_version, "protocolVersion"),
            (claims.build_identity == expectation.build_identity, "buildIdentity"),
            (claims.artifact_generation == expectation.artifact_generation, "artifactGeneration"),
            (claims.daemon_boot_id == token.daemon_boot_id, "daemonBootID"),
            (claims.device_id == token.device_id.as_str(), "deviceID"),
            (claims.boot_identity == token.boot_identity, "bootIdentity"),
            (claims.session_id == token.session_id, "sessionID"),
            (claims.generation_ordinal == token.ordinal, "generationOrdinal"),
            (claims.nonce == expectation.nonce, "nonce"),
        ];
        if let Some((_, field)) = checks.into_iter().find(|(matches, _)| !matches) {
            return Err(ProtocolError::FieldMismatch { field }.into());
        }
        Ok(AndroidValidatedRunnerHandshake {
            runner_instance_id: claims.runner_instance_id,
            runner_challenge: claims.runner_challenge,
            generation_token: token.clone(),
        })
    }

    /// `HMAC-SHA256(secret, domain || 0x00 || runnerChallenge || 0x00 || runnerInstanceID || 0x00 ||
    /// nonce)`, each field as its UTF-8 bytes exactly as carried in the handshake claims,
    /// base64-encoded. The Runner draws `runnerChallenge` per connection, so the proof cannot be
    /// replayed.
    pub(crate) fn accepted_proof(
        runner_challenge: &str,
        runner_instance_id: &str,
        nonce: &str,
        secret: &[u8],
    ) -> Result<String, AndroidRunnerError> {
        if secret.len() < Self::MINIMUM_SECRET_BYTES {
            return Err(ProtocolError::InvalidSecret.into());
        }
        let message =
            [Self::ACCEPTED_PROOF_DOMAIN, runner_challenge, runner_instance_id, nonce].join("\0");
        let mut mac = keyed(secret)?;
        mac.update(message.as_bytes());
        Ok(STANDARD.encode(mac.finalize().into_bytes()))
    }

    pub(crate) fn accepted_body(
        handshake: &AndroidValidatedRunnerHandshake,
        expectation: &AndroidRunnerHandshakeExpectation,
        secret: &[u8],
    ) -> Result<Vec<u8>, AndroidRunnerError> {
        let proof = Self::accepted_proof(
            &handshake.runner_challenge,
            &handshake.runner_instance_id,
            &expectation.nonce,
            secret,
        )?;
        Self::encode(
            &AndroidRunnerEnvelope {
                version: Self::VERSION,
                kind: message_type::ACCEPTED.to_owned(),
                request_id: None,
                payload: AndroidRunnerAcceptedPayload { proof },
            },
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
        )
    }
}

fn random_bytes(count: usize) -> TrailResult<Vec<u8>> {
    let mut bytes = vec![0; count];
    getrandom::fill(&mut bytes).map_err(|_| {
        TrailError::new(TrailErrorCode::Internal, "The host could not produce random bytes.")
    })?;
    Ok(bytes)
}

fn keyed(secret: &[u8]) -> Result<Hmac<Sha256>, AndroidRunnerError> {
    Hmac::<Sha256>::new_from_slice(secret).map_err(|_| ProtocolError::InvalidSecret.into())
}

fn signature(claims: &AndroidRunnerHandshakeClaims, secret: &[u8]) -> Result<Hmac<Sha256>, AndroidRunnerError> {
    let canonical = canonical_json::to_vec(claims)
        .map_err(|_| AndroidRunnerError::from(ProtocolError::MalformedFrame))?;
    let mut mac = keyed(secret)?;
    mac.update(&canonical);
    Ok(mac)
}

fn validate_identity_bounds(claims: &AndroidRunnerHandshakeClaims) -> Result<(), AndroidRunnerError> {
    let values = [
        &claims.product,
        &claims.platform,
        &claims.build_identity,
        &claims.artifact_generation,
        &claims.daemon_boot_id,
        &claims.device_id,
        &claims.boot_identity,
        &claims.session_id,
        &claims.runner_instance_id,
        &claims.nonce,
        &claims.runner_challenge,
    ];
    let valid = values.into_iter().all(|value| AndroidRunnerPrivateProtocol::is_bounded_identity(value))
        && claims.runner_challenge.len() >= AndroidRunnerPrivateProtocol::MINIMUM_CHALLENGE_BASE64_BYTES
        && claims.generation_ordinal > 0
        && claims.generation_ordinal <= i64::MAX as u64;
    if valid { Ok(()) } else { Err(ProtocolError::MalformedFrame.into()) }
}
