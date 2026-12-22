//! The bearer credential of one daemon boot: 32 random bytes as 64 lowercase hex digits, in a file
//! only this user can read.

use std::fmt;
use std::path::PathBuf;

use trail_host::{DaemonInfrastructureError, DaemonInfrastructureResult, DaemonSecureFile};

/// The token every local request carries. It never prints itself.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct DaemonBearerToken {
    raw_value: String,
}

impl DaemonBearerToken {
    pub const BYTE_COUNT: usize = 32;
    pub const ENCODED_CHARACTER_COUNT: usize = Self::BYTE_COUNT * 2;

    /// A token read from its file; anything but 64 lowercase hex digits is refused.
    pub fn new(raw_value: impl Into<String>) -> DaemonInfrastructureResult<Self> {
        let raw_value = raw_value.into();
        if raw_value.len() != Self::ENCODED_CHARACTER_COUNT || !raw_value.bytes().all(Self::is_lowercase_hex_digit) {
            return Err(DaemonInfrastructureError::invalid_state("invalid_bearer_token_encoding"));
        }
        Ok(Self { raw_value })
    }

    /// A new random token. Fails only when the system has no random source to read.
    pub fn generate() -> DaemonInfrastructureResult<Self> {
        let mut bytes = [0u8; Self::BYTE_COUNT];
        getrandom::fill(&mut bytes)
            .map_err(|_| DaemonInfrastructureError::invalid_state("bearer_token_random_source_unavailable"))?;
        let mut raw_value = String::with_capacity(Self::ENCODED_CHARACTER_COUNT);
        for byte in bytes {
            raw_value.push_str(&format!("{byte:02x}"));
        }
        Ok(Self { raw_value })
    }

    pub fn raw_value(&self) -> &str {
        &self.raw_value
    }

    /// Whether `candidate` is this token, in time that does not depend on where they differ.
    pub fn matches(&self, candidate: &str) -> bool {
        if candidate.len() != Self::ENCODED_CHARACTER_COUNT {
            return false;
        }
        Self::constant_time_equal(self.raw_value.as_bytes(), candidate.as_bytes())
    }

    pub fn constant_time_equal(expected: &[u8], candidate: &[u8]) -> bool {
        let compared = expected.len().max(candidate.len());
        let mut difference = expected.len() ^ candidate.len();
        for index in 0..compared {
            let expected_byte = expected.get(index).copied().unwrap_or(0);
            let candidate_byte = candidate.get(index).copied().unwrap_or(0);
            difference |= usize::from(expected_byte ^ candidate_byte);
        }
        difference == 0
    }

    fn is_lowercase_hex_digit(character: u8) -> bool {
        character.is_ascii_digit() || (b'a'..=b'f').contains(&character)
    }
}

impl fmt::Display for DaemonBearerToken {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("<redacted>")
    }
}

impl fmt::Debug for DaemonBearerToken {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("<redacted>")
    }
}

/// Where one boot keeps its token.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonTokenStore {
    pub token_path: PathBuf,
}

impl DaemonTokenStore {
    pub fn new(token_path: impl Into<PathBuf>) -> Self {
        Self { token_path: token_path.into() }
    }

    /// Generates this boot's token and writes it, readable only by this user.
    pub fn create_per_boot_token(&self) -> DaemonInfrastructureResult<DaemonBearerToken> {
        let token = DaemonBearerToken::generate()?;
        DaemonSecureFile::write_atomically(token.raw_value.as_bytes(), &self.token_path)?;
        Ok(token)
    }

    pub fn read(&self) -> DaemonInfrastructureResult<DaemonBearerToken> {
        let data = DaemonSecureFile::read_user_only(&self.token_path, DaemonBearerToken::ENCODED_CHARACTER_COUNT)?;
        let encoded = String::from_utf8(data)
            .map_err(|_| DaemonInfrastructureError::invalid_state("bearer_token_is_not_utf8"))?;
        DaemonBearerToken::new(encoded)
    }
}
