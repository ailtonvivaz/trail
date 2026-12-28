use std::cmp::Ordering;
use std::fmt;

use serde::{Deserialize, Serialize};

/// A product version. `major.minor.patch` compares by number; anything else sorts before it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct TrailProductVersion(String);

impl TrailProductVersion {
    pub fn new(value: impl Into<String>) -> Self {
        Self(value.into())
    }

    /// The version this build was compiled as.
    pub fn current() -> Self {
        Self::new(env!("CARGO_PKG_VERSION"))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub(super) fn components(&self) -> Option<[u64; 3]> {
        let mut numbers = [0; 3];
        let mut parts = self.0.split('.');
        for number in &mut numbers {
            let part = parts.next()?;
            if part.is_empty()
                || !part.bytes().all(|byte| byte.is_ascii_digit())
                || (part.starts_with('0') && part.len() != 1)
            {
                return None;
            }
            *number = part.parse().ok()?;
        }
        parts.next().is_none().then_some(numbers)
    }
}

impl Ord for TrailProductVersion {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self.components(), other.components()) {
            (Some(left), Some(right)) => left.cmp(&right),
            (None, Some(_)) => Ordering::Less,
            (Some(_), None) => Ordering::Greater,
            (None, None) => self.0.cmp(&other.0),
        }
    }
}

impl PartialOrd for TrailProductVersion {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl fmt::Display for TrailProductVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}
