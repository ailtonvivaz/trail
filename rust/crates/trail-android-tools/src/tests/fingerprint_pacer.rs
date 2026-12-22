use std::time::Duration;

use trail_base::{DeviceId, DeviceNamespace};

use super::support::AVD;
use crate::AndroidFingerprintPacer;

fn device() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, AVD).unwrap()
}

#[test]
fn no_failure_means_no_wait() {
    assert_eq!(AndroidFingerprintPacer::default().delay_before_touch(&device()), Duration::ZERO);
}

#[test]
fn a_failure_holds_the_next_touch_past_the_back_off() {
    let pacer = AndroidFingerprintPacer::default();
    pacer.record_failure(&device());

    let wait = pacer.delay_before_touch(&device());

    assert!(wait > Duration::from_millis(400) && wait <= Duration::from_millis(600));
}

#[test]
fn a_match_ends_the_failure_streak() {
    let pacer = AndroidFingerprintPacer::default();
    pacer.record_failure(&device());
    pacer.record_success(&device());

    assert_eq!(pacer.delay_before_touch(&device()), Duration::ZERO);
}

#[test]
fn back_off_and_expiry_follow_the_hals_table() {
    assert_eq!(AndroidFingerprintPacer::backoff(1), Duration::from_millis(500));
    assert_eq!(AndroidFingerprintPacer::backoff(3), Duration::from_secs(3));
    assert_eq!(AndroidFingerprintPacer::backoff(5), Duration::from_secs(10));
    assert_eq!(AndroidFingerprintPacer::expiration(2), Duration::from_secs(10));
    assert_eq!(AndroidFingerprintPacer::expiration(4), Duration::from_secs(60));
    assert_eq!(AndroidFingerprintPacer::expiration(9), Duration::from_secs(600));
}
