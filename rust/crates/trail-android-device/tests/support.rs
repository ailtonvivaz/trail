//! Sample data the tests share.

#![allow(dead_code)]

use std::collections::HashMap;

use trail_android::adb::parse_device_list;
use trail_android_device::{AndroidDeviceIdentity, AndroidPhysicalDeviceInventory, AndroidPhysicalDeviceObservation};

pub fn identity(serial: &str, manufacturer: &str, model: &str, release: &str, sdk: i64) -> AndroidDeviceIdentity {
    AndroidDeviceIdentity {
        serial_number: serial.to_owned(),
        manufacturer: manufacturer.to_owned(),
        model: model.to_owned(),
        release_version: release.to_owned(),
        sdk_level: Some(sdk),
        ..AndroidDeviceIdentity::default()
    }
}

pub fn moto() -> AndroidDeviceIdentity {
    identity("TESTSERIAL01", "motorola", "moto g54 5G", "15", 35)
}

pub fn identities(pairs: &[(&str, AndroidDeviceIdentity)]) -> HashMap<String, AndroidDeviceIdentity> {
    pairs.iter().map(|(serial, identity)| ((*serial).to_owned(), identity.clone())).collect()
}

pub fn observe(
    text: &str,
    pairs: &[(&str, AndroidDeviceIdentity)],
) -> Vec<AndroidPhysicalDeviceObservation> {
    AndroidPhysicalDeviceInventory::observe(&parse_device_list(text), &identities(pairs))
}

pub fn first(text: &str, pairs: &[(&str, AndroidDeviceIdentity)]) -> AndroidPhysicalDeviceObservation {
    observe(text, pairs).into_iter().next().expect("a device")
}
