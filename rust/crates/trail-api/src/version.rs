use std::fmt;
use std::str::FromStr;

use serde::{Deserialize, Serialize};

/// Version of the daemon protocol: the `ProtocolVersion` schema, and `major.minor` as text.
///
/// On one computer, client and daemon speak only the same version. Trail Mobile updates on its own
/// schedule, so the remote listener speaks every version from [`Self::MINIMUM`] to
/// [`Self::CURRENT`], whichever the app asks for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProtocolVersion {
    pub major: u16,
    pub minor: u16,
}

impl ProtocolVersion {
    /// The version these types describe: `info.version` of the OpenAPI contract.
    pub const CURRENT: Self = Self { major: 0, minor: 10 };

    /// The oldest version the remote listener still speaks. It goes up only with a change that
    /// breaks what Trail Mobile reaches; a change that only adds leaves it alone.
    pub const MINIMUM: Self = Self { major: 0, minor: 5 };
}

impl fmt::Display for ProtocolVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}", self.major, self.minor)
    }
}

/// The text is not `digits.digits`, or a part does not fit in 16 bits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ParseProtocolVersionError;

impl fmt::Display for ParseProtocolVersionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("protocol version must be `major.minor`")
    }
}

impl std::error::Error for ParseProtocolVersionError {}

impl FromStr for ProtocolVersion {
    type Err = ParseProtocolVersionError;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        // `u16::from_str` also takes a leading `+`, which the wire form does not.
        let part = |part: &str| {
            if part.bytes().all(|byte| byte.is_ascii_digit()) { part.parse::<u16>().ok() } else { None }
        };
        let (major, minor) = text.split_once('.').ok_or(ParseProtocolVersionError)?;
        match (part(major), part(minor)) {
            (Some(major), Some(minor)) => Ok(Self { major, minor }),
            _ => Err(ParseProtocolVersionError),
        }
    }
}
