//! Random bytes from the system's cryptographically secure generator: pairing secrets, nonces,
//! identifiers and certificate serial numbers.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

/// `count` random bytes. Fails only when the system has no random source to read.
pub(crate) fn random_bytes(count: usize) -> TrailResult<Vec<u8>> {
    let mut bytes = vec![0u8; count];
    getrandom::fill(&mut bytes)
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The host could not produce random bytes."))?;
    Ok(bytes)
}

/// `byte_count` random bytes as lowercase hex.
pub(crate) fn random_hex(byte_count: usize) -> TrailResult<String> {
    Ok(lowercase_hex(&random_bytes(byte_count)?))
}

pub(crate) fn lowercase_hex(bytes: &[u8]) -> String {
    let mut text = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        text.push_str(&format!("{byte:02x}"));
    }
    text
}
