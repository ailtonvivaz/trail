//! The product version a daemon or a client reports.

use std::cmp::Ordering;

use serde::{Deserialize, Serialize};

/// A version such as `0.4.0`, written as its text. Versions that are three plain numbers order
/// numerically; anything else orders before them.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ProductVersion(pub String);

impl ProductVersion {
    pub fn new(value: impl Into<String>) -> Self {
        Self(value.into())
    }

    fn components(&self) -> Option<[i64; 3]> {
        let parts: Vec<&str> = self.0.split('.').collect();
        if parts.len() != 3 {
            return None;
        }
        let mut numbers = [0; 3];
        for (slot, part) in numbers.iter_mut().zip(parts) {
            if !part.bytes().all(|byte| byte.is_ascii_digit())
                || (part.starts_with('0') && part.len() > 1)
            {
                return None;
            }
            *slot = part.parse().ok()?;
        }
        Some(numbers)
    }
}

impl Ord for ProductVersion {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self.components(), other.components()) {
            (Some(left), Some(right)) => left.cmp(&right),
            (None, Some(_)) => Ordering::Less,
            (Some(_), None) => Ordering::Greater,
            (None, None) => self.0.cmp(&other.0),
        }
    }
}

impl PartialOrd for ProductVersion {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl std::fmt::Display for ProductVersion {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}
