//! Core Text: the fonts, line breaking and line drawing the captions and the badge need, and the
//! places a text may break.

use std::ffi::c_void;
use std::ptr::NonNull;

use objc2_core_foundation::{
    CFAttributedString, CFDictionary, CFNumber, CFRange, CFRetained, CFString, CFStringTokenizer, CFType, CGFloat,
    kCFStringTokenizerUnitLineBreak,
};
use objc2_core_graphics::CGContext;

use super::bitmap::Color;

/// `kCTFontUIFontSystem` and `kCTFontUIFontEmphasizedSystem`.
const SYSTEM: u32 = 2;
const EMPHASIZED_SYSTEM: u32 = 3;
/// The semibold weight.
const SEMIBOLD: f64 = 0.3;

#[link(name = "CoreText", kind = "framework")]
#[allow(non_upper_case_globals)]
unsafe extern "C" {
    static kCTFontAttributeName: &'static CFString;
    static kCTForegroundColorAttributeName: &'static CFString;
    static kCTFontTraitsAttribute: &'static CFString;
    static kCTFontWeightTrait: &'static CFString;

    fn CTFontCreateUIFontForLanguage(kind: u32, size: CGFloat, language: *const c_void) -> *mut c_void;
    fn CTFontCreateWithName(name: *const c_void, size: CGFloat, matrix: *const c_void) -> *mut c_void;
    fn CTFontCopyFontDescriptor(font: *const c_void) -> *mut c_void;
    fn CTFontDescriptorCreateCopyWithAttributes(descriptor: *const c_void, attributes: *const c_void) -> *mut c_void;
    fn CTFontCreateWithFontDescriptor(descriptor: *const c_void, size: CGFloat, matrix: *const c_void) -> *mut c_void;
    fn CTFontGetAscent(font: *const c_void) -> CGFloat;
    fn CTFontGetDescent(font: *const c_void) -> CGFloat;
    fn CTFontGetLeading(font: *const c_void) -> CGFloat;
    fn CTTypesetterCreateWithAttributedString(text: *const c_void) -> *mut c_void;
    fn CTTypesetterSuggestLineBreak(typesetter: *const c_void, start: isize, width: f64) -> isize;
    fn CTTypesetterCreateLine(typesetter: *const c_void, range: CFRange) -> *mut c_void;
    fn CTLineGetTypographicBounds(
        line: *const c_void,
        ascent: *mut CGFloat,
        descent: *mut CGFloat,
        leading: *mut CGFloat,
    ) -> f64;
    fn CTLineGetTrailingWhitespaceWidth(line: *const c_void) -> f64;
    fn CTLineDraw(line: *const c_void, context: *const c_void);
}

/// A Core Text object this process owns one reference of.
struct Object(CFRetained<CFType>);

impl Object {
    /// # Safety
    ///
    /// `object` must be null or a CF object returned retained by a `Create` or `Copy` function.
    unsafe fn created(object: *mut c_void) -> Option<Self> {
        // SAFETY: the caller's guarantee.
        NonNull::new(object.cast::<CFType>()).map(|object| Self(unsafe { CFRetained::from_raw(object) }))
    }

    fn pointer(&self) -> *const c_void {
        let object: &CFType = &self.0;
        std::ptr::from_ref(object).cast()
    }
}

fn pointer<T>(object: &T) -> *const c_void {
    std::ptr::from_ref(object).cast()
}

pub(crate) struct Font(Option<Object>);

impl Font {
    fn system(kind: u32, fallback: &str, size: f64) -> Option<Object> {
        // SAFETY: a null language takes the user's; the result is retained.
        unsafe { Object::created(CTFontCreateUIFontForLanguage(kind, size, std::ptr::null())) }.or_else(|| {
            let name = CFString::from_str(fallback);
            // SAFETY: `name` is alive and no matrix is passed; the result is retained.
            unsafe { Object::created(CTFontCreateWithName(pointer(&*name), size, std::ptr::null())) }
        })
    }

    pub(crate) fn emphasized_system(size: f64) -> Self {
        Self(Self::system(EMPHASIZED_SYSTEM, "Helvetica-Bold", size))
    }

    pub(crate) fn semibold_system(size: f64) -> Self {
        let Some(system) = Self::system(SYSTEM, "Helvetica", size) else { return Self(None) };
        let weight = CFNumber::new_f64(SEMIBOLD);
        // SAFETY: constants Core Text exports for the life of the process.
        let (weight_key, traits_key) = unsafe { (kCTFontWeightTrait, kCTFontTraitsAttribute) };
        let traits = CFDictionary::<CFString, CFNumber>::from_slices(&[weight_key], &[&weight]);
        let attributes =
            CFDictionary::<CFString, CFDictionary<CFString, CFNumber>>::from_slices(&[traits_key], &[&traits]);
        // SAFETY: the font and attributes are alive; both results are retained.
        let font = unsafe {
            Object::created(CTFontCopyFontDescriptor(system.pointer()))
                .and_then(|descriptor| {
                    Object::created(CTFontDescriptorCreateCopyWithAttributes(
                        descriptor.pointer(),
                        pointer(&*attributes),
                    ))
                })
                .and_then(|semibold| {
                    Object::created(CTFontCreateWithFontDescriptor(semibold.pointer(), size, std::ptr::null()))
                })
        };
        Self(font.or(Some(system)))
    }

    /// Ascent, descent and leading.
    pub(crate) fn metrics(&self) -> (f64, f64, f64) {
        let Some(font) = &self.0 else { return (0.0, 0.0, 0.0) };
        // SAFETY: the font is alive.
        unsafe { (CTFontGetAscent(font.pointer()), CTFontGetDescent(font.pointer()), CTFontGetLeading(font.pointer())) }
    }
}

/// Breaks a text set in one font and color into lines. Positions are UTF-16 units.
pub(crate) struct Typesetter {
    object: Object,
    length: usize,
}

impl Typesetter {
    pub(crate) fn new(text: &str, font: &Font, color: &Color) -> Option<Self> {
        let font = font.0.as_ref()?;
        let string = CFString::from_str(text);
        // SAFETY: constants Core Text exports for the life of the process.
        let keys = unsafe { [kCTFontAttributeName, kCTForegroundColorAttributeName] };
        let color: &CFType = color.cg().as_ref();
        let attributes = CFDictionary::<CFString, CFType>::from_slices(&keys, &[&font.0, color]);
        // SAFETY: the dictionary has the value type each attribute takes.
        let attributed = unsafe { CFAttributedString::new(None, Some(&string), Some(attributes.as_opaque())) }?;
        // SAFETY: the attributed string is alive; the result is retained.
        let object = unsafe { Object::created(CTTypesetterCreateWithAttributedString(pointer(&*attributed))) }?;
        Some(Self { object, length: text.encode_utf16().count() })
    }

    /// How many units fit a line of `width` that starts at `start`.
    pub(crate) fn line_length(&self, start: usize, width: f64) -> usize {
        if start >= self.length {
            return 0;
        }
        // SAFETY: `start` is inside the text.
        let count = unsafe { CTTypesetterSuggestLineBreak(self.object.pointer(), start as isize, width) };
        usize::try_from(count).unwrap_or(0).min(self.length - start)
    }

    pub(crate) fn line(&self, start: usize, count: usize) -> Option<Line> {
        if start.checked_add(count)? > self.length {
            return None;
        }
        let range = CFRange { location: start as isize, length: count as isize };
        // SAFETY: the range is inside the text; the result is retained.
        unsafe { Object::created(CTTypesetterCreateLine(self.object.pointer(), range)) }.map(Line)
    }
}

pub(crate) struct Line(Object);

impl Line {
    pub(crate) fn width(&self) -> f64 {
        // SAFETY: the line is alive, and the metrics not asked for are null.
        unsafe {
            CTLineGetTypographicBounds(
                self.0.pointer(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        }
    }

    pub(crate) fn trailing_whitespace_width(&self) -> f64 {
        // SAFETY: the line is alive.
        unsafe { CTLineGetTrailingWhitespaceWidth(self.0.pointer()) }
    }

    pub(super) fn draw(&self, context: &CGContext) {
        // SAFETY: the line and context are alive.
        unsafe { CTLineDraw(self.0.pointer(), pointer(context)) };
    }
}

/// The end of each stretch that stays on one line, by the language's own rules (Chinese has no
/// spaces), up to the text's end, in UTF-16 units.
pub(crate) fn line_break_ends(text: &str) -> Vec<usize> {
    let length = text.encode_utf16().count();
    let string = CFString::from_str(text);
    let range = CFRange { location: 0, length: length as isize };
    // SAFETY: the range is the whole string.
    let tokenizer =
        unsafe { CFStringTokenizer::new(None, Some(&string), range, kCFStringTokenizerUnitLineBreak, None) };
    let Some(tokenizer) = tokenizer else { return vec![length] };
    let mut ends = Vec::new();
    while !tokenizer.advance_to_next_token().is_empty() {
        let token = tokenizer.current_token_range();
        if let Ok(end) = usize::try_from(token.location + token.length) {
            ends.push(end);
        }
    }
    if ends.last() != Some(&length) {
        ends.push(length);
    }
    ends
}
