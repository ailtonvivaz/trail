//! `AXPMacPlatformElement`, read with one bridge token.

use std::mem::transmute;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use objc2::rc::Retained;
use objc2::runtime::{NSObjectProtocol as _, Sel};
use objc2::sel;
use objc2_foundation::{NSArray, NSDictionary, NSNull, NSNumber, NSObject, NSString, NSValue};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::{PlatformObject, pooled};

use super::runtime::{get_object, get_object_with, implementation};
use super::translator::{Translator, bind_translation, translation_of};
use crate::elements::{AccessibilityElements, Attributes, AxValue, RequestBudget};
use crate::errors::unavailable;

pub(crate) type Element = Retained<NSObject>;

pub(crate) struct BridgedElements<'a> {
    pub translator: &'a Translator,
    pub token: &'a str,
    pub cancelled: &'a Arc<AtomicBool>,
}

impl BridgedElements<'_> {
    /// The object an element is in the guest, when the translation names it: its process and its
    /// object id.
    pub fn object_identity(element: &Element) -> Option<(i32, u64)> {
        let process = process_id(element)?;
        let translation = PlatformObject::new(translation_of(element)?);
        let object = translation.unsigned("objectID").filter(|&object| object != 0)?;
        Some((process, object))
    }
}

impl AccessibilityElements for BridgedElements<'_> {
    type Element = Element;

    fn identity(&self, element: &Element) -> usize {
        Retained::as_ptr(element).addr()
    }

    fn bind(&mut self, element: &Element) -> TrailResult<()> {
        pooled(|| bind_translation(element, self.token))
    }

    fn attributes(&mut self, element: &Element, names: &[&'static str]) -> TrailResult<Attributes<Element>> {
        pooled(|| {
            let keys: Vec<Retained<NSString>> = names.iter().map(|name| NSString::from_str(name)).collect();
            let request = NSArray::from_retained_slice(&keys);
            let dictionary = get_object_with(element, sel!(accessibilityMultipleAttributes:), &request)
                .and_then(|answer| answer.downcast::<NSDictionary>().ok())
                .ok_or_else(|| {
                    unavailable(
                        "AXPTranslator does not expose bounded batch attribute reads.",
                        "ios_accessibility_attribute_batch_unavailable",
                        Vec::new(),
                    )
                })?;
            Ok(names
                .iter()
                .zip(&keys)
                .filter_map(|(&name, key)| {
                    let value = dictionary.objectForKey(key)?.downcast::<NSObject>().ok()?;
                    Some((name, decode(&value)?))
                })
                .collect())
        })
    }

    fn attribute_names(&mut self, element: &Element) -> Vec<String> {
        pooled(|| {
            let Some(names) = get_object(element, sel!(accessibilityAttributeNames))
                .and_then(|answer| answer.downcast::<NSArray>().ok())
            else {
                return Vec::new();
            };
            names
                .to_vec()
                .into_iter()
                .filter_map(|name| name.downcast::<NSString>().ok().map(|name| name.to_string()))
                .collect()
        })
    }

    fn process_id(&mut self, element: &Element) -> Option<i32> {
        pooled(|| process_id(element))
    }

    fn element_at(&mut self, point: (f64, f64), display_id: u32) -> TrailResult<Option<Element>> {
        pooled(|| {
            let Some(translation) = self.translator.translation_at(point, display_id, self.token)? else {
                return Ok(None);
            };
            self.translator.element(&translation, self.token)
        })
    }

    fn frontmost_process_id(&self) -> TrailResult<Option<i32>> {
        pooled(|| Ok(self.translator.frontmost_translation(self.token)?.as_deref().and_then(translation_pid)))
    }

    fn request_budget(&self) -> Option<RequestBudget> {
        self.translator.delegate.request_budget(self.token)
    }

    fn is_equal(&self, left: &Element, right: &Element) -> bool {
        left.isEqual(Some(right))
    }

    fn hash(&self, element: &Element) -> u64 {
        element.hash() as u64
    }

    fn request_count(&self) -> usize {
        self.translator.delegate.statistics(self.token).count
    }

    fn check_cancelled(&self) -> TrailResult<()> {
        if self.cancelled.load(Ordering::Relaxed) {
            return Err(TrailError::new(TrailErrorCode::Internal, "The accessibility read was cancelled."));
        }
        Ok(())
    }
}

/// The process behind an element's translation (`AXPTranslationObject.pid`), or `None` when the
/// active Xcode does not expose it.
fn process_id(element: &NSObject) -> Option<i32> {
    translation_of(element).as_deref().and_then(translation_pid)
}

fn translation_pid(translation: &NSObject) -> Option<i32> {
    let selector = sel!(pid);
    let imp = implementation(translation, selector)?;
    // SAFETY: the method takes no argument and returns a `pid_t`.
    Some(unsafe {
        let function: unsafe extern "C" fn(*const NSObject, Sel) -> i32 = transmute(imp);
        function(translation, selector)
    })
}

/// `None` for `NSNull`, which stands for an attribute the element lacks.
fn decode(value: &NSObject) -> Option<AxValue<Element>> {
    if value.downcast_ref::<NSNull>().is_some() {
        return None;
    }
    if let Some(text) = value.downcast_ref::<NSString>() {
        return Some(AxValue::Text(text.to_string()));
    }
    // Before `NSValue`, which `NSNumber` is a kind of.
    if let Some(number) = value.downcast_ref::<NSNumber>() {
        return Some(AxValue::Number {
            double: number.as_f64(),
            unsigned: number.as_u64(),
            boolean: number.as_bool(),
            text: number.stringValue().to_string(),
        });
    }
    if let Some(list) = value.downcast_ref::<NSArray>() {
        let elements = list.to_vec().into_iter().filter_map(|item| item.downcast::<NSObject>().ok()).collect();
        return Some(AxValue::Elements(elements));
    }
    if let Some(boxed) = value.downcast_ref::<NSValue>() {
        if let Some(rect) = boxed.get_rect() {
            return Some(AxValue::Rect {
                x: rect.origin.x,
                y: rect.origin.y,
                width: rect.size.width,
                height: rect.size.height,
            });
        }
        if let Some(point) = boxed.get_point() {
            return Some(AxValue::Point { x: point.x, y: point.y });
        }
    }
    Some(AxValue::Other)
}
