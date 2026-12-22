//! `AXPTranslator`, the process's one translator of accessibility requests.

use std::mem::transmute;

use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol as _, Sel};
use objc2::sel;
use objc2_foundation::{NSMutableDictionary, NSObject, NSPoint, NSString};
use trail_base::TrailResult;
use trail_ios_toolchain::native::{platform_class, pooled};

use super::delegate::TranslationDelegate;
use super::runtime::{class_implementation, get_object, get_object_with, keep, required, send_object};
use crate::errors::{selector_unavailable, unavailable};

#[derive(Clone)]
pub(crate) struct Translator {
    object: Retained<NSObject>,
    pub delegate: Retained<TranslationDelegate>,
}

// SAFETY: the translator is not tied to a thread. Whoever holds one uses it under the bridge's
// process-wide lock, and the delegate's state is behind its own locks.
unsafe impl Send for Translator {}

impl Translator {
    /// The shared translator with a delegate of this process's own installed. Requires
    /// AccessibilityPlatformTranslation to be loaded.
    pub fn shared() -> TrailResult<Self> {
        let code = "ios_accessibility_translator_unavailable";
        pooled(|| {
            let class = platform_class(c"AXPTranslator").ok_or_else(|| {
                unavailable("AccessibilityPlatformTranslation did not expose AXPTranslator.", code, Vec::new())
            })?;
            let selector = sel!(sharedInstance);
            let imp = class_implementation(class, selector).ok_or_else(|| selector_unavailable("sharedInstance"))?;
            // SAFETY: the class method takes no argument and returns an object, kept at once.
            let object = unsafe {
                let function: unsafe extern "C" fn(*const objc2::runtime::AnyClass, Sel) -> *mut AnyObject =
                    transmute(imp);
                keep(function(class, selector))
            }
            .ok_or_else(|| unavailable("AXPTranslator shared instance is unavailable.", code, Vec::new()))?;
            let delegate = TranslationDelegate::create();
            send_object(&object, sel!(setBridgeTokenDelegate:), &delegate)?;
            Ok(Self { object, delegate })
        })
    }

    /// Clears the translator's element cache. The framework never evicts entries, so when a guest
    /// recycles view addresses across screen transitions (React Native tabs, modals, lists),
    /// reused elements answer a stale role and stale cached values. `None` when there is no
    /// mutable cache to clear.
    pub fn clear_cache(&self) -> Option<usize> {
        clear_element_cache(&self.object)
    }

    pub fn frontmost_translation(&self, token: &str) -> TrailResult<Option<Retained<NSObject>>> {
        let selector = sel!(frontmostApplicationWithDisplayId:bridgeDelegateToken:);
        let imp = required(&self.object, selector)?;
        let token = NSString::from_str(token);
        // SAFETY: the method takes a display id and the token and returns an object, kept at once.
        Ok(unsafe {
            let function: unsafe extern "C" fn(*const NSObject, Sel, u32, *const NSString) -> *mut AnyObject =
                transmute(imp);
            keep(function(&*self.object, selector, 0, &*token))
        })
    }

    pub fn translation_at(
        &self,
        (x, y): (f64, f64),
        display_id: u32,
        token: &str,
    ) -> TrailResult<Option<Retained<NSObject>>> {
        let selector = sel!(objectAtPoint:displayId:bridgeDelegateToken:);
        let imp = required(&self.object, selector)?;
        let token = NSString::from_str(token);
        // SAFETY: the method takes a point, a display id and the token and returns an object, kept
        // at once.
        Ok(unsafe {
            let function: unsafe extern "C" fn(*const NSObject, Sel, NSPoint, u32, *const NSString) -> *mut AnyObject =
                transmute(imp);
            keep(function(&*self.object, selector, NSPoint::new(x, y), display_id, &*token))
        })
    }

    /// The element of a translation, bound to `token`.
    pub fn element(&self, translation: &NSObject, token: &str) -> TrailResult<Option<Retained<NSObject>>> {
        set_bridge_token(translation, token)?;
        let selector = sel!(macPlatformElementFromTranslation:);
        if !self.object.respondsToSelector(selector) {
            return Err(selector_unavailable("macPlatformElementFromTranslation:"));
        }
        let Some(element) = get_object_with(&self.object, selector, translation) else { return Ok(None) };
        bind_translation(&element, token)?;
        Ok(Some(element))
    }
}

/// The element's translation object.
pub(super) fn translation_of(element: &NSObject) -> Option<Retained<NSObject>> {
    get_object(element, sel!(translation))
}

pub(super) fn bind_translation(element: &NSObject, token: &str) -> TrailResult<()> {
    match translation_of(element) {
        Some(translation) => set_bridge_token(&translation, token),
        None => Ok(()),
    }
}

fn set_bridge_token(translation: &NSObject, token: &str) -> TrailResult<()> {
    send_object(translation, sel!(setBridgeDelegateToken:), &NSString::from_str(token))
}

fn clear_element_cache(translator: &NSObject) -> Option<usize> {
    pooled(|| {
        let cache = get_object(translator, sel!(fakeElementCache))?.downcast::<NSMutableDictionary>().ok()?;
        let evicted = cache.count();
        if evicted > 0 {
            cache.removeAllObjects();
        }
        Some(evicted)
    })
}

#[cfg(test)]
mod tests {
    use objc2::{AllocAnyThread as _, DefinedClass as _, define_class, msg_send};
    use objc2_foundation::NSDictionary;

    use super::*;

    define_class!(
        // SAFETY: `NSObject` has no subclassing requirements and the class implements no `Drop`.
        #[unsafe(super(NSObject))]
        #[name = "TrailAccessibilityFakeTranslator"]
        #[ivars = Option<Retained<NSObject>>]
        struct FakeTranslator;

        impl FakeTranslator {
            #[unsafe(method_id(fakeElementCache))]
            fn cache(&self) -> Option<Retained<NSObject>> {
                self.ivars().clone()
            }
        }
    );

    fn translator_with(cache: Option<Retained<NSObject>>) -> Retained<NSObject> {
        let this = FakeTranslator::alloc().set_ivars(cache);
        // SAFETY: `NSObject`'s initializer.
        let this: Retained<FakeTranslator> = unsafe { msg_send![super(this), init] };
        Retained::into_super(this)
    }

    #[test]
    fn clearing_empties_a_mutable_element_cache_and_ignores_an_absent_one() {
        let cache = NSMutableDictionary::<NSString, NSString>::new();
        for (key, value) in [("uid-1", "stale-button"), ("uid-2", "stale-tab")] {
            cache.insert(&*NSString::from_str(key), &NSString::from_str(value));
        }
        let cache: Retained<NSObject> = Retained::into_super(Retained::into_super(cache));
        let translator = translator_with(Some(cache.clone()));
        assert_eq!(clear_element_cache(&translator), Some(2));
        assert_eq!(cache.downcast_ref::<NSMutableDictionary>().map(|cache| cache.count()), Some(0));
        assert_eq!(clear_element_cache(&translator), Some(0));
        // A missing or immutable cache never crashes.
        assert_eq!(clear_element_cache(&NSObject::new()), None);
        assert_eq!(clear_element_cache(&translator_with(None)), None);
        let immutable = NSDictionary::from_retained_objects(&[&*NSString::from_str("a")], &[NSString::from_str("b")]);
        let immutable: Retained<NSObject> = Retained::into_super(immutable);
        assert_eq!(clear_element_cache(&translator_with(Some(immutable))), None);
    }
}
