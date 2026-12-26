//! One restart over a paired connection, independent of the retired tunnel.

use std::ffi::{CStr, c_char};

use idevice::IdeviceService;
use idevice::services::diagnostics_relay::DiagnosticsRelayClient;

use crate::{
    LOCKDOWN_TIMEOUT, LockdownFailure, Transport, c_string_into_raw, classify, provider_for,
};

/// Sends one restart request. Free the result with `trail_idevice_string_free`.
///
/// # Safety
/// `udid` must be null or a valid NUL-terminated C string. Transport 0 is USB.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_restart_json(
    udid: *const c_char,
    transport: u32,
) -> *mut c_char {
    if udid.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(udid) = unsafe { CStr::from_ptr(udid) }.to_str() else {
        return std::ptr::null_mut();
    };
    let reply = match restart(udid, Transport::from_abi(transport)) {
        Ok(()) => serde_json::json!({"ok":true}),
        Err((kind, message)) => {
            serde_json::json!({"ok":false,"error":{"kind":kind,"message":message}})
        }
    };
    c_string_into_raw(reply.to_string())
}

fn restart(udid: &str, transport: Transport) -> Result<(), LockdownFailure> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| ("other", format!("runtime: {error}")))?;
    runtime.block_on(async {
        tokio::time::timeout(LOCKDOWN_TIMEOUT, async {
            let provider = provider_for(udid, transport, "trail-restart").await?;
            let mut relay = DiagnosticsRelayClient::connect(&*provider)
                .await
                .map_err(|error| classify(&error))?;
            relay.restart().await.map_err(|error| classify(&error))
        })
        .await
        .map_err(|_| ("other", "restart request timed out".to_string()))?
    })
}
