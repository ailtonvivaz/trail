//! Asking an object which optional traits it implements.
//!
//! A connection to a device does different things on different platforms: every one answers a ping,
//! only some fold, only some have a screen reader. The runtime holds the least common trait and
//! asks for the rest when it needs it. The object offers itself under each trait it implements, so
//! a crate can define a capability the base trait has never heard of.
//!
//! ```
//! use std::sync::Arc;
//! use trail_base::{Capabilities, CapabilityRequest, capability_of};
//!
//! trait Connection: Capabilities {}
//! trait Foldable: Send + Sync {
//!     fn angle(&self) -> u16;
//! }
//!
//! struct Phone;
//! impl Foldable for Phone {
//!     fn angle(&self) -> u16 { 180 }
//! }
//! impl Capabilities for Phone {
//!     fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
//!         request.offer::<dyn Foldable>(|| self.clone());
//!     }
//! }
//! impl Connection for Phone {}
//!
//! let connection: Arc<dyn Connection> = Arc::new(Phone);
//! assert_eq!(capability_of::<dyn Foldable, _>(&connection).unwrap().angle(), 180);
//! ```

use std::any::{Any, TypeId};
use std::sync::Arc;

/// Supertrait of a trait whose implementations may have further capabilities.
pub trait Capabilities: Send + Sync {
    /// Offers this object under each optional trait it implements, with
    /// [`CapabilityRequest::offer`]. An object with none keeps the default.
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        let _ = request;
    }
}

/// One question: "do you implement this trait?"
pub struct CapabilityRequest {
    wanted: TypeId,
    /// `Arc<T>` of the wanted trait, once offered.
    found: Option<Box<dyn Any>>,
}

impl CapabilityRequest {
    /// Offers the trait `T`. `make` runs only when it is the one asked for.
    pub fn offer<T: ?Sized + 'static>(&mut self, make: impl FnOnce() -> Arc<T>) -> &mut Self {
        if self.found.is_none() && self.wanted == TypeId::of::<T>() {
            self.found = Some(Box::new(make()));
        }
        self
    }
}

/// `object` as the trait `T` (written `dyn Trait`), or `None` when it does not implement it.
pub fn capability_of<T: ?Sized + 'static, O: Capabilities + ?Sized>(object: &Arc<O>) -> Option<Arc<T>> {
    let mut request = CapabilityRequest { wanted: TypeId::of::<T>(), found: None };
    object.clone().offer_capabilities(&mut request);
    request.found?.downcast::<Arc<T>>().ok().map(|found| *found)
}

#[cfg(test)]
mod tests {
    use super::*;

    trait Connection: Capabilities {}
    trait Input: Send + Sync {
        fn tap(&self) -> &'static str;
    }
    trait Fold: Send + Sync {}

    struct Emulator;
    impl Input for Emulator {
        fn tap(&self) -> &'static str {
            "tapped"
        }
    }
    impl Capabilities for Emulator {
        fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
            request.offer::<dyn Input>(|| self.clone());
        }
    }
    impl Connection for Emulator {}

    struct Bare;
    impl Capabilities for Bare {}
    impl Connection for Bare {}

    #[test]
    fn answers_only_the_traits_it_offers() {
        let emulator: Arc<dyn Connection> = Arc::new(Emulator);
        assert_eq!(capability_of::<dyn Input, _>(&emulator).unwrap().tap(), "tapped");
        assert!(capability_of::<dyn Fold, _>(&emulator).is_none());
        let bare: Arc<dyn Connection> = Arc::new(Bare);
        assert!(capability_of::<dyn Input, _>(&bare).is_none());
    }

    #[test]
    fn asking_does_not_keep_the_object_alive() {
        let emulator: Arc<dyn Connection> = Arc::new(Emulator);
        drop(capability_of::<dyn Input, _>(&emulator));
        assert_eq!(Arc::strong_count(&emulator), 1);
    }
}
