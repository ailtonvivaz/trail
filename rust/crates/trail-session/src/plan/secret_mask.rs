//! Secret values kept out of the text Trail writes about a plan.

use std::collections::HashSet;

/// Hides secret values in the text Trail itself writes about a plan: step summaries, messages,
/// notes and logs. The screen read back is the platform's: a secure field shows dots there.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Default)]
pub struct SecretMask {
    /// Longest first, so a secret that contains another is hidden whole.
    secrets: Vec<String>,
}

impl SecretMask {
    pub const PLACEHOLDER: &'static str = "••••";

    pub fn new<S: Into<String>>(secrets: impl IntoIterator<Item = S>) -> Self {
        let unique: HashSet<String> = secrets.into_iter().map(Into::into).filter(|secret| !secret.is_empty()).collect();
        let mut secrets: Vec<String> = unique.into_iter().collect();
        // Longest first (by characters); equal lengths in a fixed order so the mask is deterministic.
        secrets.sort_by(|a, b| b.chars().count().cmp(&a.chars().count()).then_with(|| a.cmp(b)));
        Self { secrets }
    }

    pub fn none() -> Self {
        Self::default()
    }

    pub fn is_empty(&self) -> bool {
        self.secrets.is_empty()
    }

    pub fn apply(&self, text: &str) -> String {
        self.secrets.iter().fold(text.to_owned(), |masked, secret| masked.replace(secret.as_str(), Self::PLACEHOLDER))
    }

    /// Whether `text` holds a secret: a value that must not leave the daemon unmasked.
    pub fn reveals(&self, text: &str) -> bool {
        self.secrets.iter().any(|secret| text.contains(secret.as_str()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hides_a_secret_that_contains_another_whole() {
        let mask = SecretMask::new(["pass", "password123", ""]);
        assert_eq!(mask.apply("type password123 then pass"), "type •••• then ••••");
        assert!(mask.reveals("my pass"));
        assert!(!mask.reveals("nothing here"));
        assert!(SecretMask::none().is_empty());
        assert_eq!(SecretMask::none().apply("text"), "text");
    }
}
