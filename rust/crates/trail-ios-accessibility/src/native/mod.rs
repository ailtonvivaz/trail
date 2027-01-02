//! The only code here that talks to CoreSimulator, AccessibilityPlatformTranslation and AppKit,
//! behind a safe interface.
#![allow(unsafe_code)]

mod delegate;
mod device;
mod elements;
mod role_description;
mod runtime;
mod translator;

pub(crate) use delegate::{ClientTypes, TokenRegistration, TranslationDelegate};
pub(crate) use device::*;
pub(crate) use elements::BridgedElements;
pub(crate) use role_description::app_own_role_description;
pub(crate) use translator::Translator;
