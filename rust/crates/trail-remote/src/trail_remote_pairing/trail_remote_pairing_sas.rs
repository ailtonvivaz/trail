//! The commit-then-reveal confirmation code of nearby pairing, shared by the device and the daemon
//! so both compute the same bytes. Pure: no I/O.
//!
//! Notation: `fp` is the 32 raw bytes of the SHA-256 of the daemon authority's DER (not the hex
//! string); `kh` is the SHA-256 of the device key's SubjectPublicKeyInfo DER (`key_hash`); `Nm` and
//! `Np` are 32 random bytes from the Mac and the device. Every field has a fixed length and the
//! labels are fixed, so the concatenations are unambiguous.
//!
//! ```text
//! Cm   = SHA-256("trail.pair.commit.v1" ‖ fp ‖ kh ‖ Nm)
//! d    = SHA-256("trail.pair.sas.v1"    ‖ fp ‖ kh ‖ Np ‖ Nm)
//! code = (big-endian u64 of d[0..8]) mod 1_000_000, zero-padded to 6 digits
//! ```
//!
//! The labels are ASCII bytes with no terminator or length prefix.

use sha2::{Digest, Sha256};
use thiserror::Error;
use trail_base::TrailResult;

use crate::random::random_bytes;

/// The pairing code's computations; a namespace, never built.
#[derive(Debug, Clone, Copy)]
pub enum TrailRemotePairingSAS {}

/// A field that does not have its fixed length.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum TrailRemotePairingSASInputError {
    #[error("{field} must be {expected} bytes, not {actual}")]
    InvalidLength { field: String, expected: usize, actual: usize },
}

impl TrailRemotePairingSAS {
    pub const COMMIT_LABEL: &'static str = "trail.pair.commit.v1";
    pub const CODE_LABEL: &'static str = "trail.pair.sas.v1";
    pub const FINGERPRINT_LENGTH: usize = 32;
    pub const KEY_HASH_LENGTH: usize = 32;
    pub const NONCE_LENGTH: usize = 32;

    /// 32 bytes from the system's cryptographically secure generator.
    pub fn make_nonce() -> TrailResult<Vec<u8>> {
        random_bytes(Self::NONCE_LENGTH)
    }

    /// `kh`: SHA-256 of the key's SubjectPublicKeyInfo DER.
    pub fn key_hash(subject_public_key_info_der: &[u8]) -> Vec<u8> {
        Sha256::digest(subject_public_key_info_der).to_vec()
    }

    /// `Cm`, what the Mac commits to before it sees the device's nonce.
    pub fn commitment(
        authority_fingerprint: &[u8],
        key_hash: &[u8],
        mac_nonce: &[u8],
    ) -> Result<Vec<u8>, TrailRemotePairingSASInputError> {
        check(authority_fingerprint, Self::FINGERPRINT_LENGTH, "authorityFingerprint")?;
        check(key_hash, Self::KEY_HASH_LENGTH, "keyHash")?;
        check(mac_nonce, Self::NONCE_LENGTH, "macNonce")?;
        Ok(digest(Self::COMMIT_LABEL, &[authority_fingerprint, key_hash, mac_nonce]))
    }

    /// Whether `commitment` is the one `mac_nonce` opens, compared in constant time. Malformed
    /// inputs are simply not a match.
    pub fn verify(commitment: &[u8], authority_fingerprint: &[u8], key_hash: &[u8], mac_nonce: &[u8]) -> bool {
        let Ok(expected) = Self::commitment(authority_fingerprint, key_hash, mac_nonce) else { return false };
        constant_time_equal(&expected, commitment)
    }

    /// The six digits both screens show, zero-padded ("007 042" is shown by the UI, not here).
    pub fn code(
        authority_fingerprint: &[u8],
        key_hash: &[u8],
        device_nonce: &[u8],
        mac_nonce: &[u8],
    ) -> Result<String, TrailRemotePairingSASInputError> {
        check(authority_fingerprint, Self::FINGERPRINT_LENGTH, "authorityFingerprint")?;
        check(key_hash, Self::KEY_HASH_LENGTH, "keyHash")?;
        check(device_nonce, Self::NONCE_LENGTH, "deviceNonce")?;
        check(mac_nonce, Self::NONCE_LENGTH, "macNonce")?;
        let d = digest(Self::CODE_LABEL, &[authority_fingerprint, key_hash, device_nonce, mac_nonce]);
        let value = d[..8].iter().fold(0u64, |value, &byte| (value << 8) | u64::from(byte)) % 1_000_000;
        Ok(format!("{value:06}"))
    }

    /// Raw bytes of a lowercase or uppercase hex string (the form fingerprints travel in), `None`
    /// when it is not valid hex.
    pub fn bytes(hex: &str) -> Option<Vec<u8>> {
        let digits = hex.as_bytes();
        if digits.len() % 2 != 0 {
            return None;
        }
        digits.chunks(2).map(|pair| Some((nibble(pair[0])? << 4) | nibble(pair[1])?)).collect()
    }
}

fn nibble(character: u8) -> Option<u8> {
    match character {
        b'0'..=b'9' => Some(character - b'0'),
        b'a'..=b'f' => Some(character - b'a' + 10),
        b'A'..=b'F' => Some(character - b'A' + 10),
        _ => None,
    }
}

fn digest(label: &str, parts: &[&[u8]]) -> Vec<u8> {
    let mut hasher = Sha256::new();
    hasher.update(label.as_bytes());
    for part in parts {
        hasher.update(part);
    }
    hasher.finalize().to_vec()
}

fn check(value: &[u8], expected: usize, field: &str) -> Result<(), TrailRemotePairingSASInputError> {
    if value.len() != expected {
        return Err(TrailRemotePairingSASInputError::InvalidLength {
            field: field.to_owned(),
            expected,
            actual: value.len(),
        });
    }
    Ok(())
}

fn constant_time_equal(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |difference, (x, y)| difference | (x ^ y)) == 0
}
