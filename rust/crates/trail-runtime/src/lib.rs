//! The shared product runtime of Trail: sessions, perception and waits, consumed the same way by
//! every client of the daemon.
//!
//! This part covers device identity and selection: canonical [`DeviceId`]s, the short references
//! derived from them, and the grammar of device selectors.

#![forbid(unsafe_code)]

mod device_id;
mod device_reference;
mod device_selection;

pub use device_id::{DeviceId, DeviceNamespace};
pub use device_reference::{
    DeviceReferenceCatalog, DeviceReferenceDigest, DeviceSelectionScope,
    Sha256DeviceReferenceDigest,
};
pub use device_selection::{
    AUTOMATIC_SELECTOR, DeviceSelection, DeviceSelectionSource, DeviceSelector,
    SESSION_SELECTOR_PREFIX, SessionBindings, resolve_crash_device, resolve_device_selector,
    resolve_known_device, resolve_operable_device, session_default, should_refresh_inventory,
};

#[cfg(test)]
mod test_support;
