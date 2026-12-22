//! Ids Trail generates, behind a trait so a test can predict them.

use std::sync::Arc;

pub trait RuntimeIdGenerator: Send + Sync {
    fn make_id(&self, prefix: &str) -> String;
}

pub type SharedIdGenerator = Arc<dyn RuntimeIdGenerator>;

/// `<prefix>-<lowercase UUID>`.
#[derive(Debug, Clone, Copy, Default)]
pub struct UuidRuntimeIdGenerator;

impl RuntimeIdGenerator for UuidRuntimeIdGenerator {
    fn make_id(&self, prefix: &str) -> String {
        format!("{prefix}-{}", uuid::Uuid::new_v4())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_id_is_its_prefix_and_a_lowercase_uuid() {
        let id = UuidRuntimeIdGenerator.make_id("session");
        let uuid = id.strip_prefix("session-").unwrap();
        assert_eq!(uuid.len(), 36);
        assert_eq!(uuid, uuid.to_lowercase());
    }
}
