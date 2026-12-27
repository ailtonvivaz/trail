use crate::support;

use std::path::Path;

use support::{read, temp_directory, write};
use trail_android_setup::{AndroidLicenseError, AndroidLicenseStore};

const SDK_HASH: &str = "24333f8a63b6825ea9c5514f83c2829b004d1fee";
const ARM_HASH: &str = "859f317696f67ef3d7f30a50a5560e7834b43903";
const FOREIGN: &str = "fffffffffffffffffffffffffffffffffffffff0";
const SDK: &str = "android-sdk-license";
const ARM: &str = "android-sdk-arm-dbt-license";

fn license(sdk: &Path) -> std::path::PathBuf {
    sdk.join("licenses").join(SDK)
}

#[test]
fn accepting_creates_the_files() {
    let sdk = temp_directory();
    let store = AndroidLicenseStore;
    assert!(!store.is_accepted(SDK, sdk.path()));
    store.accept(&[SDK, ARM], sdk.path()).unwrap();
    assert!(store.is_accepted(SDK, sdk.path()));
    assert!(store.is_accepted(ARM, sdk.path()));
    assert_eq!(read(&sdk.path().join("licenses").join(ARM)), format!("{ARM_HASH}\n"));
}

#[test]
fn appending_keeps_a_foreign_hash_line() {
    let sdk = temp_directory();
    write(&license(sdk.path()), format!("\n{FOREIGN}"));
    AndroidLicenseStore.accept(&[SDK], sdk.path()).unwrap();
    assert_eq!(read(&license(sdk.path())), format!("\n{FOREIGN}\n{SDK_HASH}\n"));
}

#[test]
fn accepting_twice_changes_nothing() {
    let sdk = temp_directory();
    let before = format!("  {SDK_HASH}  \n");
    write(&license(sdk.path()), &before);
    AndroidLicenseStore.accept(&[SDK], sdk.path()).unwrap();
    assert_eq!(read(&license(sdk.path())), before);
    assert!(AndroidLicenseStore.is_accepted(SDK, sdk.path()));
}

#[test]
fn a_foreign_hash_alone_is_not_accepted() {
    let sdk = temp_directory();
    write(&license(sdk.path()), format!("{FOREIGN}\n"));
    assert!(!AndroidLicenseStore.is_accepted(SDK, sdk.path()));
}

#[test]
fn the_preview_license_is_unsupported_and_nothing_is_written() {
    let sdk = temp_directory();
    let preview = "android-sdk-preview-license";
    let error = AndroidLicenseStore.accept(&[SDK, preview], sdk.path()).unwrap_err();
    assert_eq!(error, AndroidLicenseError::Unsupported { id: preview.to_owned() });
    assert!(!sdk.path().join("licenses").exists());
}
