//! The Darwin-notification channel (P-e, ABI 9): observes a list of notification names through its own
//! `notification_proxy` connection (the lock-state one in `generation.rs` stays as it is) and delivers each relay
//! as `{"kind":"element","value":{"name":"..."}}`, then `{"kind":"ended","error":null|{"kind":...,"message":...}}`
//! when the proxy dies or the link fails. A close ends the task silently.

use std::ffi::{c_char, c_void};
use std::sync::Arc;

use idevice::rsd::RsdHandshake;
use idevice::services::notification_proxy::NotificationProxyClient;
use idevice::tcp::handle::AdapterHandle;
use serde_json::{Value as Json, json};
use tokio::task::JoinHandle;

use crate::generation::{Failure, TrailIDeviceGeneration};
use crate::tools::{
    ChannelShared, ChannelSink, ToolsCommand, TrailIDeviceChannel, TrailIDeviceChannelCallback, failure, text,
};
use crate::tools_channel::{CALL_TIMEOUT, connect_service, fail_open, open_event_channel};

/// Most names one channel may observe.
const MAX_NAMES: usize = 32;

/// Parses and validates `names_json`: a non-empty array of at most 32 non-empty strings.
pub(crate) fn parse_names(names_json: &str) -> Result<Vec<String>, String> {
    let value: Json = serde_json::from_str(names_json).map_err(|error| format!("names_json is not JSON: {error}"))?;
    let Some(items) = value.as_array() else {
        return Err("names_json must be an array of notification names".to_string());
    };
    if items.is_empty() || items.len() > MAX_NAMES {
        return Err(format!("names_json must hold between 1 and {MAX_NAMES} names"));
    }
    let mut names = Vec::with_capacity(items.len());
    for item in items {
        match item.as_str() {
            Some(name) if !name.is_empty() => {
                if !names.iter().any(|known| known == name) {
                    names.push(name.to_string());
                }
            }
            _ => return Err("every notification name must be a non-empty string".to_string()),
        }
    }
    Ok(names)
}

/// The event of one relayed notification.
pub(crate) fn element_json(name: &str) -> Json {
    json!({"kind": "element", "value": {"name": name}})
}

/// Connects the proxy, observes every name and spawns the delivery task.
pub(crate) async fn open(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    names: Vec<String>,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
) -> Result<JoinHandle<()>, Failure> {
    let mut client: NotificationProxyClient = connect_service(adapter, rsd, "the notification proxy").await?;
    for name in &names {
        match tokio::time::timeout(CALL_TIMEOUT, client.observe_notification(name.as_str())).await {
            Ok(Ok(())) => {}
            Ok(Err(error)) => return Err(failure(&error)),
            Err(_) => return Err(("timeout", "observing a notification timed out".to_string())),
        }
    }
    Ok(tokio::spawn(run(client, sink, shared)))
}

async fn run(mut client: NotificationProxyClient, sink: ChannelSink, shared: Arc<ChannelShared>) {
    let error = loop {
        match client.receive_notification().await {
            Ok(name) => {
                if !sink.deliver(&shared, &element_json(&name)) {
                    return;
                }
            }
            Err(error) => break failure(&error),
        }
    };
    sink.deliver(&shared, &json!({"kind": "ended", "error": {"kind": error.0, "message": error.1}}));
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Opens the Darwin-notification channel: `names_json` is a JSON array of 1 to 32 notification names (for example
/// `["com.apple.mobile.application_installed"]`); `callback` receives, on the generation thread, one
/// `{"kind":"element","value":{"name":"..."}}` per relayed notification and a last
/// `{"kind":"ended","error":null|{"kind":...,"message":...}}`. One `notification_proxy` connection per channel.
/// Callback, `context` and close rules as for `trail_idevice_generation_coredevice_stream_open`; end it with
/// `trail_idevice_channel_close`. `*out_json` is `{"ok":true,"error":null}` or an error (`rejected` for bad
/// names). Returns NULL on failure. Blocks (bounded to ~25 s).
///
/// # Safety
/// `generation` null or live; `names_json` a valid C string; `out_json` a valid pointer; `context` valid until
/// `trail_idevice_channel_close` returns, or until this call returns NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_notifications_open(
    generation: *const TrailIDeviceGeneration,
    names_json: *const c_char,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    if unsafe { generation.as_ref() }.is_none() {
        return std::ptr::null_mut();
    }
    let parsed = match unsafe { text(names_json) } {
        Some(names_json) => parse_names(names_json),
        None => Err("names_json is required".to_string()),
    };
    let names = match parsed {
        Ok(names) => names,
        Err(message) => return fail_open(out_json, ("rejected", message)),
    };
    unsafe {
        open_event_channel(generation, callback, context, out_json, |sink, shared, reply| {
            ToolsCommand::OpenNotifications { names, sink, shared, reply }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_are_validated_and_deduplicated() {
        assert_eq!(parse_names(r#"["a.b","c.d","a.b"]"#).unwrap(), vec!["a.b", "c.d"]);
        assert!(parse_names("[]").is_err());
        assert!(parse_names(r#"{"a":1}"#).is_err());
        assert!(parse_names(r#"["ok",""]"#).is_err());
        assert!(parse_names(r#"["ok",3]"#).is_err());
        assert!(parse_names("not json").is_err());
        let many = serde_json::to_string(&(0..33).map(|n| format!("n.{n}")).collect::<Vec<_>>()).unwrap();
        assert!(parse_names(&many).is_err());
    }

    #[test]
    fn a_relay_is_one_name_element() {
        assert_eq!(
            element_json("com.apple.mobile.application_installed"),
            json!({"kind": "element", "value": {"name": "com.apple.mobile.application_installed"}})
        );
    }
}
