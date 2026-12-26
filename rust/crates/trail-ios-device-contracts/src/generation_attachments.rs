use std::any::{Any, TypeId};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

type Values = HashMap<TypeId, Arc<dyn Any + Send + Sync>>;

/// State a tool provider keeps for exactly one Session generation, owned by that generation's
/// connection (no global registry, no cache beside the Session). It lives and dies with the
/// connection, so a new generation starts empty and nothing needs to remember to clean it.
///
/// The connection is the only owner; providers reach it through the connection they borrow and never
/// keep it.
#[derive(Default)]
pub struct IosDeviceGenerationAttachments {
    values: Mutex<Values>,
}

impl IosDeviceGenerationAttachments {
    pub fn new() -> Self {
        Self::default()
    }

    /// The attachment of type `V` when one was already created; never creates it.
    pub fn existing<V: Any + Send + Sync>(&self) -> Option<Arc<V>> {
        self.lock().get(&TypeId::of::<V>()).and_then(|value| value.clone().downcast().ok())
    }

    /// The attachment of type `V`, created by `create` on first use.
    pub fn value<V: Any + Send + Sync>(&self, create: impl FnOnce() -> V) -> Arc<V> {
        let mut values = self.lock();
        if let Some(existing) = values.get(&TypeId::of::<V>()).and_then(|value| value.clone().downcast::<V>().ok()) {
            return existing;
        }
        let made = Arc::new(create());
        values.insert(TypeId::of::<V>(), made.clone());
        made
    }

    fn lock(&self) -> MutexGuard<'_, Values> {
        self.values.lock().unwrap_or_else(PoisonError::into_inner)
    }
}
