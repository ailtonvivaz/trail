use trail_application::{
    ApplicationIcon, ApplicationIconAvailability, ApplicationIconCache, ApplicationIconCacheKey,
    ApplicationIconLimits, ApplicationIconUnavailableReason,
};
use trail_base::DeviceId;

const APP: &str = "com.example.app";

fn png(suffix: u8) -> Vec<u8> {
    vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, suffix]
}

fn key(device: &DeviceId, application: &str, revision: &str) -> ApplicationIconCacheKey {
    ApplicationIconCacheKey::new(device.clone(), application, revision).unwrap()
}

#[test]
fn available_bytes_produce_a_stable_content_revision() {
    let first = ApplicationIcon::new(APP, "IMAGE/PNG", png(1)).unwrap();
    let same = ApplicationIcon::new(APP, "image/png", png(1)).unwrap();
    let changed = ApplicationIcon::new(APP, "image/png", png(2)).unwrap();

    let descriptor = &first.descriptor;
    assert_eq!(
        descriptor.availability,
        ApplicationIconAvailability::Available
    );
    assert_eq!(descriptor.media_type.as_deref(), Some("image/png"));
    assert_eq!(
        Some(descriptor.byte_count),
        first.data.as_ref().map(Vec::len)
    );
    assert_eq!(descriptor.sha256, descriptor.revision);
    assert_eq!(descriptor.revision, same.descriptor.revision);
    assert_ne!(descriptor.revision, changed.descriptor.revision);
}

#[test]
fn unavailable_icons_carry_a_typed_reason_and_no_asset_metadata() {
    let reason = ApplicationIconUnavailableReason::IconNotDeclared;
    let icon = ApplicationIcon::unavailable(APP, reason).unwrap();

    assert_eq!(
        icon.descriptor.availability,
        ApplicationIconAvailability::Unavailable(reason)
    );
    assert_eq!(icon.descriptor.media_type, None);
    assert_eq!(icon.descriptor.byte_count, 0);
    assert_eq!(icon.descriptor.sha256, None);
    assert_eq!(icon.descriptor.revision, None);
    assert_eq!(icon.data, None);
    assert_eq!(
        serde_json::to_string(&icon.descriptor.availability).unwrap(),
        r#"{"unavailable":{"_0":"icon_not_declared"}}"#
    );
}

#[test]
fn a_wrong_media_type_or_an_oversized_payload_is_refused() {
    assert!(ApplicationIcon::new(APP, "image/jpeg", png(1)).is_err());
    let oversized = vec![0x89; ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES + 1];
    assert!(ApplicationIcon::new(APP, "image/png", oversized).is_err());
}

#[test]
fn a_source_revision_change_fences_the_previous_cache_entry() {
    let device = DeviceId::parse("ios-simulator:fixture").unwrap();
    let old_key = key(&device, APP, "artifact-1");
    let new_key = key(&device, APP, "artifact-2");
    let old = ApplicationIcon::new(APP, "image/png", png(1)).unwrap();
    let new = ApplicationIcon::new(APP, "image/png", png(2)).unwrap();
    let mut cache = ApplicationIconCache::default();

    cache.insert(old, old_key.clone()).unwrap();
    cache.insert(new.clone(), new_key.clone()).unwrap();

    assert_eq!(cache.value(&old_key), None);
    assert_eq!(cache.value(&new_key), Some(&new));
    assert_eq!(cache.count(), 1);
    assert_eq!(cache.total_payload_bytes(), new.descriptor.byte_count);
}

#[test]
fn the_entry_bound_evicts_the_oldest_independent_identity() {
    let device = DeviceId::parse("android-emulator:fixture").unwrap();
    let first_key = key(&device, "com.example.one", "1");
    let second_key = key(&device, "com.example.two", "1");
    let first = ApplicationIcon::new("com.example.one", "image/png", png(1)).unwrap();
    let second = ApplicationIcon::new("com.example.two", "image/png", png(2)).unwrap();
    let mut cache =
        ApplicationIconCache::new(1, ApplicationIconLimits::MAXIMUM_CACHE_PAYLOAD_BYTES);

    cache.insert(first, first_key.clone()).unwrap();
    cache.insert(second.clone(), second_key.clone()).unwrap();

    assert_eq!(cache.value(&first_key), None);
    assert_eq!(cache.value(&second_key), Some(&second));
    assert_eq!(cache.count(), 1);
}
