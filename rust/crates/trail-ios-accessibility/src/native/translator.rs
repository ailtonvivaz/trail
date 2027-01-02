//! `AXPTranslator`, the process's one translator of accessibility requests.

use std::ffi::CStr;
use std::mem::transmute;

use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, NSObjectProtocol as _, Sel};
use objc2::{ffi, sel};
use objc2_foundation::{NSMutableDictionary, NSObject, NSPoint, NSString};
use trail_base::TrailResult;
use trail_ios_toolchain::native::{platform_class, pooled};
use trail_logging::LogValue;

use super::delegate::TranslationDelegate;
use super::runtime::{class_implementation, get_object, get_object_with, keep, required, send_object};
use crate::elements::TREE_LOG;
use crate::errors::{selector_unavailable, unavailable};

#[derive(Clone)]
pub(crate) struct Translator {
    object: Retained<NSObject>,
    pub delegate: Retained<TranslationDelegate>,
}

// SAFETY: the translator is not tied to a thread. Whoever holds one uses it only in its turn (see
// [`crate::turn`]), and the delegate's state is behind its own locks.
unsafe impl Send for Translator {}

/// The elements the translator gave one read, by their object ids in the guest. Two devices can use
/// the same id, so a read never finds another's elements. Emptied when dropped.
pub(crate) struct ElementCache {
    translator: Retained<NSObject>,
    elements: Retained<NSMutableDictionary>,
}

impl ElementCache {
    /// The translator uses this one from now on.
    pub fn put_back(&self) {
        if let Err(error) = send_object(&self.translator, sel!(setFakeElementCache:), &self.elements) {
            TREE_LOG.debug("AXPTranslator refused an element cache", &[("cause", LogValue::error(&error))]);
        }
    }

    fn is_in_use(&self) -> bool {
        get_object(&self.translator, sel!(fakeElementCache))
            .is_some_and(|cache| Retained::as_ptr(&cache).addr() == Retained::as_ptr(&self.elements).addr())
    }
}

impl Drop for ElementCache {
    fn drop(&mut self) {
        pooled(|| self.elements.removeAllObjects());
    }
}

/// Whether the translator writes to the very cache it is given: a copy would be one it cannot
/// write to.
fn retains_its_cache(translator: &AnyClass) -> bool {
    // SAFETY: a live class and a C string.
    let property = unsafe { ffi::class_getProperty(translator, c"fakeElementCache".as_ptr()) };
    if property.is_null() {
        return false;
    }
    // SAFETY: a live property, whose attributes are a C string valid for as long as its class.
    let attributes = unsafe { CStr::from_ptr(ffi::property_getAttributes(property)) };
    is_settable_and_retained(&attributes.to_string_lossy())
}

/// Reads a property's encoded attributes, such as `T@"NSMutableDictionary",&,N,V_name`.
fn is_settable_and_retained(attributes: &str) -> bool {
    let has = |wanted: &str| attributes.split(',').any(|attribute| attribute == wanted);
    has("&") && !has("R")
}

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

    /// An empty element cache, in use from now on. `None` when the translator keeps to its own.
    pub fn start_own_cache(&self) -> Option<ElementCache> {
        pooled(|| {
            if !retains_its_cache(self.object.class()) {
                return None;
            }
            let cache = ElementCache { translator: self.object.clone(), elements: NSMutableDictionary::new() };
            cache.put_back();
            cache.is_in_use().then_some(cache)
        })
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
    use std::cell::RefCell;

    use objc2::{AllocAnyThread as _, DefinedClass as _, Message as _, define_class, msg_send};
    use objc2_foundation::NSDictionary;

    use super::*;

    define_class!(
        // SAFETY: `NSObject` has no subclassing requirements and the class implements no `Drop`.
        #[unsafe(super(NSObject))]
        #[name = "TrailAccessibilityFakeTranslator"]
        #[ivars = RefCell<Option<Retained<NSObject>>>]
        struct FakeTranslator;

        impl FakeTranslator {
            #[unsafe(method_id(fakeElementCache))]
            fn cache(&self) -> Option<Retained<NSObject>> {
                self.ivars().borrow().clone()
            }

            #[unsafe(method(setFakeElementCache:))]
            fn set_cache(&self, cache: &NSObject) {
                *self.ivars().borrow_mut() = Some(cache.retain());
            }
        }
    );

    fn translator_with(cache: Option<Retained<NSObject>>) -> Retained<NSObject> {
        let this = FakeTranslator::alloc().set_ivars(RefCell::new(cache));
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

    #[test]
    fn a_read_that_goes_on_has_its_own_elements_again_and_leaves_none_when_it_ends() {
        let translator = translator_with(None);
        let read = |ids: &[&str]| {
            let elements = NSMutableDictionary::<NSString, NSString>::new();
            for id in ids {
                elements.insert(&*NSString::from_str(id), &NSString::from_str("element"));
            }
            let elements: Retained<NSObject> = Retained::into_super(Retained::into_super(elements));
            let elements = elements.downcast::<NSMutableDictionary>().expect("a mutable dictionary");
            let cache = ElementCache { translator: translator.clone(), elements };
            cache.put_back();
            cache
        };
        let elements_in_use = || {
            let cache = get_object(&translator, sel!(fakeElementCache))?;
            cache.downcast::<NSMutableDictionary>().ok().map(|cache| cache.count())
        };
        let first = read(&["1", "2"]);
        let second = read(&["1"]);
        assert_eq!((first.is_in_use(), second.is_in_use(), elements_in_use()), (false, true, Some(1)));
        first.put_back();
        assert_eq!((first.is_in_use(), second.is_in_use(), elements_in_use()), (true, false, Some(2)));
        drop(first);
        assert_eq!(elements_in_use(), Some(0));
    }

    #[test]
    fn only_a_property_that_keeps_the_object_it_is_given_takes_a_cache() {
        assert!(is_settable_and_retained(r#"T@"NSMutableDictionary",&,N,V_fakeElementCache"#));
        assert!(!is_settable_and_retained(r#"T@"NSMutableDictionary",C,N,V_fakeElementCache"#));
        assert!(!is_settable_and_retained(r#"T@"NSMutableDictionary",R,&,N,V_fakeElementCache"#));
        // The fake answers the messages and declares no property.
        assert!(!retains_its_cache(translator_with(None).class()));
    }
}
