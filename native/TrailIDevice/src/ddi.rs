//! Read-only status of the developer disk image (DDI) through the device's `mobile_image_mounter`
//! lockdown service (I3). Nothing is mounted, unmounted or uploaded here (i3-brief: Trail never
//! mounts), and no TSS is involved.
//!
//! The mounter serves ONE client at a time (brief, trap 2): a call opens one connection, makes its
//! reads sequentially and drops it before returning, bounded by a timeout, so a stuck connection can
//! never make the next call hang.

use std::ffi::{CStr, c_char};
use std::time::Duration;

use idevice::IdeviceService;
use idevice::services::mobile_image_mounter::ImageMounter;

use crate::endpoints::{Transport, provider_for};
use crate::{LockdownFailure, classify, json_string};

/// Whole-call budget for one status read (connect, `CopyDevices`, `QueryDeveloperModeStatus`):
/// below the Doctor's 3 s per read, so a read the Doctor gave up on never keeps the single-client
/// mounter busy after it.
const DDI_TIMEOUT: Duration = Duration::from_millis(2_500);

/// Budget for each mounter command once connected.
const COMMAND_TIMEOUT: Duration = Duration::from_millis(1_200);

/// What one status read found.
struct DdiStatus {
    mounted: bool,
    developer_mode: Option<bool>,
}

/// Reads whether a developer disk image is mounted on `udid` and whether Developer Mode is on, as a
/// malloc'd JSON string:
/// `{"ok":true,"mounted":bool,"developerMode":bool|null,"error":null}` or
/// `{"ok":false,"mounted":null,"developerMode":null,"error":{"kind":"untrusted|locked|not_found|other","message":"..."}}`.
/// `developerMode` is `null` when the mounter could not answer that question (a missing answer is
/// never a failure). Free the result with `trail_idevice_string_free`. Returns null only for an
/// invalid `udid` pointer.
///
/// # Safety
/// `udid` must be null or a valid NUL-terminated C string. `transport`: 0 = USB, otherwise network.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_ddi_status_json(udid: *const c_char, transport: u32) -> *mut c_char {
    let transport = Transport::from_abi(transport);
    if udid.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(udid) = unsafe { CStr::from_ptr(udid) }.to_str() else {
        return std::ptr::null_mut();
    };
    let result = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| ("other", format!("runtime: {error}")))
        .and_then(|runtime| {
            runtime.block_on(async {
                match tokio::time::timeout(DDI_TIMEOUT, read_status(udid, transport)).await {
                    Ok(result) => result,
                    Err(_) => Err(("other", "developer disk image read timed out".to_string())),
                }
            })
        });
    crate::c_string_into_raw(status_json(result))
}

fn status_json(result: Result<DdiStatus, LockdownFailure>) -> String {
    match result {
        Ok(status) => format!(
            r#"{{"ok":true,"mounted":{},"developerMode":{},"error":null}}"#,
            status.mounted,
            status.developer_mode.map_or("null".to_string(), |value| value.to_string())
        ),
        Err((kind, message)) => format!(
            r#"{{"ok":false,"mounted":null,"developerMode":null,"error":{{"kind":"{kind}","message":{}}}}}"#,
            json_string(&message)
        ),
    }
}

/// Whether `CopyDevices` lists a mounted image. Each entry of the list is one mounted image (a
/// personalized `DeveloperDiskImage` on iOS 17+); an empty list is no image.
fn any_image_mounted(entries: &[plist::Value]) -> bool {
    entries.iter().any(|entry| entry.as_dictionary().is_some())
}

async fn read_status(udid: &str, transport: Transport) -> Result<DdiStatus, LockdownFailure> {
    let provider = provider_for(udid, transport, "trail-ddi").await?;

    // The only connection of this call; dropped (closed) before the function returns.
    let mut mounter = ImageMounter::connect(&*provider)
        .await
        .map_err(|error| classify(&error))?;
    let entries = match tokio::time::timeout(COMMAND_TIMEOUT, mounter.copy_devices()).await {
        Ok(result) => result.map_err(|error| classify(&error))?,
        Err(_) => return Err(("other", "CopyDevices timed out".to_string())),
    };
    // A device without the question (or one that answers oddly) leaves it unknown, not failed.
    let developer_mode = match tokio::time::timeout(COMMAND_TIMEOUT, mounter.query_developer_mode_status()).await {
        Ok(Ok(enabled)) => Some(enabled),
        Ok(Err(_)) | Err(_) => None,
    };
    drop(mounter);
    Ok(DdiStatus {
        mounted: any_image_mounted(&entries),
        developer_mode,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry() -> plist::Value {
        let mut dict = plist::Dictionary::new();
        dict.insert("PersonalizedImageType".into(), "DeveloperDiskImage".into());
        dict.insert("MountPath".into(), "/System/Developer".into());
        plist::Value::Dictionary(dict)
    }

    #[test]
    fn mounted_means_a_listed_image() {
        assert!(!any_image_mounted(&[]));
        assert!(any_image_mounted(&[entry()]));
        assert!(!any_image_mounted(&[plist::Value::String("x".into())]));
    }

    #[test]
    fn ok_json_shape() {
        let json = status_json(Ok(DdiStatus { mounted: true, developer_mode: Some(false) }));
        assert_eq!(json, r#"{"ok":true,"mounted":true,"developerMode":false,"error":null}"#);
        let json = status_json(Ok(DdiStatus { mounted: false, developer_mode: None }));
        assert_eq!(json, r#"{"ok":true,"mounted":false,"developerMode":null,"error":null}"#);
    }

    #[test]
    fn error_json_shape() {
        let json = status_json(Err(("locked", "say \"hi\"".to_string())));
        assert_eq!(
            json,
            r#"{"ok":false,"mounted":null,"developerMode":null,"error":{"kind":"locked","message":"say \"hi\""}}"#
        );
    }
}
