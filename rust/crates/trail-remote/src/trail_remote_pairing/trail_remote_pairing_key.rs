//! How a device's key and the daemon's authority are written when both sides name them: raw
//! SHA-256 digests. Pure: no I/O.

use sha2::{Digest, Sha256};

/// The digests nearby pairing and the USB check name a key by.
#[derive(Debug, Clone, Copy)]
pub struct TrailRemotePairingKey;

impl TrailRemotePairingKey {
    /// SHA-256 of the key's SubjectPublicKeyInfo DER.
    pub fn hash(subject_public_key_info_der: &[u8]) -> Vec<u8> {
        Sha256::digest(subject_public_key_info_der).to_vec()
    }

    /// Raw bytes of a lowercase or uppercase hex string (the form fingerprints travel in), `None`
    /// when it is not valid hex.
    pub fn bytes(hex: &str) -> Option<Vec<u8>> {
        let digits = hex.as_bytes();
        if !digits.len().is_multiple_of(2) {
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
