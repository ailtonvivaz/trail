//! The one trait vocabulary of the canonical accessibility tree.
//!
//! A trait is any yes/no fact about an element, what it is (`heading`, `checkable`, `secure`) and
//! what state it is in (`selected`, `checked`, `disabled`, `focused`). An element lists only the
//! traits that are true; the document's `observedTraits` says which ones the source could see, so
//! a trait missing from an element is `false` when observed and unknown when not.
//!
//! Names follow Apple's `UIAccessibilityTrait…` symbols, the most complete taxonomy and the one
//! VoiceOver speaks, with five names settled instead: `heading` (header), `checkable`
//! (toggleButton), `disabled` (notEnabled), `secure` (secureTextField) and `editing` (isEditing).
//! Android booleans map onto the same names. Names are platform data: never translated.

pub struct AccessibilityTraitVocabulary;

impl AccessibilityTraitVocabulary {
    /// Traits read from the node's own booleans, on both platforms, in output order.
    pub const OBSERVED_FLAGS: [&'static str; 7] = [
        "heading",
        "checkable",
        "checked",
        "selected",
        "disabled",
        "focused",
        "secure",
    ];

    /// Name of an iOS trait bit without a name in the measured runtimes. Only `detail=full` shows
    /// it.
    pub fn unknown_bit_name(bit: u32) -> String {
        format!("bit{bit}")
    }
}

/// One named bit of the iOS `UIAccessibilityTraits` mask, as AXPTranslator returns it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosAccessibilityTraitBit {
    pub bit: u32,
    /// Canonical trait name (see `AccessibilityTraitVocabulary`).
    pub name: &'static str,
    /// `false` when the bit says nothing about the element (bit 33 is on every SwiftUI element):
    /// only `detail=full` lists it.
    pub is_signal: bool,
}

const fn named(bit: u32, name: &'static str) -> IosAccessibilityTraitBit {
    IosAccessibilityTraitBit {
        bit,
        name,
        is_signal: true,
    }
}

const fn silent(bit: u32, name: &'static str) -> IosAccessibilityTraitBit {
    IosAccessibilityTraitBit {
        bit,
        name,
        is_signal: false,
    }
}

/// Every `UIAccessibilityTrait…` bit with a name in the iOS runtime, under its canonical name.
///
/// Bits and names are the table measured inside the app process on iOS 26.2 and iOS 27.2; the
/// Desktop table carries the same bits with its own UI metadata. A bit missing here stays unknown:
/// never invent a name.
pub struct IosAccessibilityTraitTable;

impl IosAccessibilityTraitTable {
    pub const BITS: &'static [IosAccessibilityTraitBit] = &[
        named(0, "button"),
        named(1, "link"),
        named(2, "image"),
        named(3, "selected"),
        named(4, "playsSound"),
        named(5, "keyboardKey"),
        named(6, "staticText"),
        named(7, "summaryElement"),
        named(8, "disabled"),
        named(9, "updatesFrequently"),
        named(10, "searchField"),
        named(11, "startsMediaSession"),
        named(12, "adjustable"),
        named(13, "allowsDirectInteraction"),
        named(14, "causesPageTurn"),
        named(15, "tabBar"),
        named(16, "heading"),
        named(17, "webContent"),
        named(18, "textEntry"),
        named(19, "pickerElement"),
        named(20, "radioButton"),
        named(21, "editing"),
        named(22, "launchIcon"),
        named(23, "statusBarElement"),
        named(24, "secure"),
        named(25, "inactive"),
        named(27, "backButton"),
        named(28, "tabButton"),
        named(30, "deleteKey"),
        named(31, "selectionDismissesItem"),
        named(32, "visited"),
        silent(33, "scrollable"),
        named(34, "spacer"),
        named(35, "tableIndex"),
        named(36, "map"),
        named(37, "textOperationsAvailable"),
        named(38, "draggable"),
        named(39, "gesturePracticeRegion"),
        named(40, "popupButton"),
        named(41, "allowsNativeSliding"),
        named(45, "touchContainer"),
        named(46, "supportsZoom"),
        named(48, "bookContent"),
        named(50, "folderIcon"),
        named(52, "menuItem"),
        named(53, "checkable"),
        named(56, "alert"),
        named(58, "allowsLayoutChangeInStatusBar"),
    ];

    pub fn by_bit(bit: u32) -> Option<&'static IosAccessibilityTraitBit> {
        Self::BITS.iter().find(|known| known.bit == bit)
    }

    /// Trait names of a mask, in bit order. Unknown and non-signal bits only with `include_all`.
    pub fn names(mask: u64, include_all: bool) -> Vec<String> {
        let mut names = Vec::new();
        for bit in (0..u64::BITS).filter(|bit| mask & (1u64 << bit) != 0) {
            match Self::by_bit(bit) {
                Some(known) => {
                    if known.is_signal || include_all {
                        names.push(known.name.to_owned());
                    }
                }
                None if include_all => {
                    names.push(AccessibilityTraitVocabulary::unknown_bit_name(bit))
                }
                None => {}
            }
        }
        names
    }
}
