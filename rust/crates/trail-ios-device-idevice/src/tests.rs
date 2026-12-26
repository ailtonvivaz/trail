use trail_device::DeviceTransport;
use trail_ios_device_link::{IosLockdownFailure, IosLockdownJson, IosLockdownReading};

use crate::IdeviceLockdownReader;

#[test]
fn a_channel_close_from_a_tunnel_callback_runs_on_the_owner_pool() {
    let owner = tokio::runtime::Builder::new_current_thread().build().unwrap();
    let tunnel = tokio::runtime::Builder::new_current_thread().build().unwrap();
    let pool = tunnel
        .block_on(crate::channel::close_on_owner(owner.handle(), || tokio::runtime::Handle::current().id()))
        .unwrap();
    assert_eq!(pool, owner.handle().id());
}

/// Reads usbmuxd only.
#[tokio::test]
async fn an_unknown_udid_comes_back_as_a_well_formed_failure() {
    let udid = "00000000-0000000000000000";
    let answer = || IdeviceLockdownReader::call_library(udid, DeviceTransport::Usb);
    let json = tokio::task::spawn_blocking(answer).await.unwrap().expect("an answer");
    assert!(IosLockdownJson::decode(&json).is_err());

    // `NotFound` with usbmuxd running; `Other` when usbmuxd is unreachable (CI).
    let failure = IdeviceLockdownReader
        .read_values(udid, DeviceTransport::Usb)
        .await
        .expect_err("a UDID usbmuxd does not list cannot be read");
    assert!(!matches!(failure, IosLockdownFailure::Untrusted(_)));
}
