//! The device pasteboard over the generation's tunnel (T2-b, ABI 9): read, replace with text, and the change
//! channel (`com.apple.coredevice.pasteboardservice`, vendored `PasteboardServiceClient`).
//!
//! Policy: a pull inlines only items up to `INLINE_LIMIT` bytes (`Threshold`); a bigger or promised item is
//! reported as promised and **never resolved** (resolving a promise asks the owning app to render the data and can
//! stall on a backgrounded one). The daemon decides what to show and what to restore (it keeps the original text
//! before the first write); this file is mechanism. Only the general pasteboard is touched.
//!
//! A snapshot is the JSON `{"changeCount":n|null,"itemCount":n,"types":["public.utf8-plain-text",...],
//! "text":s|null,"textPromised":bool,"promisedCount":n,"errorCount":n}`; the change channel delivers one per push
//! as `{"kind":"element","value":<snapshot>}`, then the terminal `{"kind":"ended",...}`.

use std::ffi::{c_char, c_void};
use std::sync::Arc;

use idevice::ReadWrite;
use idevice::core_device::{
    DataInclusionPolicy, GENERAL_PASTEBOARD, PasteboardPayload, PasteboardServiceClient, PasteboardSnapshot,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use serde_json::{Value as Json, json};
use tokio::task::JoinHandle;

use crate::generation::{EventSink, Failure, TrailIDeviceGeneration};
use crate::tools::{
    ChannelShared, ChannelSink, ToolOp, ToolOutput, ToolsCommand, TrailIDeviceChannel, TrailIDeviceChannelCallback,
    failure, into_c, rejected, run_json,
};
use crate::tools_channel::{CALL_TIMEOUT, connect_service, open_event_channel};

type Client = PasteboardServiceClient<Box<dyn ReadWrite>>;

/// Largest item the device inlines in a snapshot (the contract caps clipboard text at 4 MiB).
const INLINE_LIMIT: i64 = 4 * 1024 * 1024;
/// Largest text the daemon may write (the library holds it in one XPC message).
const MAX_TEXT_BYTES: usize = 4 * 1024 * 1024;

fn policy() -> DataInclusionPolicy {
    DataInclusionPolicy::Threshold(INLINE_LIMIT)
}

// ---------------------------------------------------------------------------------------------
// Snapshot

/// The JSON of a pasteboard snapshot (testable without a device). Counts promised and failed entries instead of
/// resolving them.
pub(crate) fn snapshot_json(snapshot: &PasteboardSnapshot) -> Json {
    let mut types: Vec<String> = Vec::new();
    let mut promised = 0usize;
    let mut errors = 0usize;
    for item in &snapshot.items {
        for uti in &item.types {
            if !types.contains(uti) {
                types.push(uti.clone());
            }
        }
        for entry in &item.data {
            match entry.payload {
                PasteboardPayload::Inline(_) => {}
                PasteboardPayload::Promised { .. } => promised += 1,
                PasteboardPayload::Error(_) => errors += 1,
            }
        }
    }
    let text = snapshot.text();
    // A text type whose bytes were promised: the text exists but was not inlined.
    let text_promised = text.is_none()
        && snapshot.items.iter().any(|item| {
            item.data.iter().any(|entry| {
                matches!(entry.payload, PasteboardPayload::Promised { .. })
                    && matches!(entry.uti.as_str(), "public.utf8-plain-text" | "public.plain-text" | "public.text")
            })
        });
    json!({
        "changeCount": snapshot.change_count,
        "itemCount": snapshot.items.len(),
        "types": types,
        "text": text,
        "textPromised": text_promised,
        "promisedCount": promised,
        "errorCount": errors,
    })
}

// ---------------------------------------------------------------------------------------------
// Actor side

/// Reads the general pasteboard (one fresh link per call).
pub(crate) async fn get(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
) -> Result<ToolOutput, Failure> {
    let mut client: Client = connect_service(adapter, rsd, "the pasteboard service").await?;
    match tokio::time::timeout(CALL_TIMEOUT, client.get_with_policy(GENERAL_PASTEBOARD, policy())).await {
        Ok(Ok(snapshot)) => Ok(ToolOutput::fields(json!({"pasteboard": snapshot_json(&snapshot)}))),
        Ok(Err(error)) => {
            events.issue(format!("pasteboard read failed: {error}"));
            Err(failure(&error))
        }
        Err(_) => Err(("timeout", "reading the pasteboard timed out".to_string())),
    }
}

/// Replaces the general pasteboard with `text`.
pub(crate) async fn set_text(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    text: &str,
) -> Result<ToolOutput, Failure> {
    let mut client: Client = connect_service(adapter, rsd, "the pasteboard service").await?;
    match tokio::time::timeout(CALL_TIMEOUT, client.set_text(text, GENERAL_PASTEBOARD)).await {
        Ok(Ok(())) => Ok(ToolOutput::fields(json!({}))),
        Ok(Err(error)) => {
            events.issue(format!("pasteboard write failed: {error}"));
            Err(failure(&error))
        }
        Err(_) => Err(("timeout", "writing the pasteboard timed out".to_string())),
    }
}

/// Subscribes to pasteboard changes (`AUTONOTIFY`) and spawns the task that delivers each push.
pub(crate) async fn open_changes(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
) -> Result<JoinHandle<()>, Failure> {
    let mut client: Client = connect_service(adapter, rsd, "the pasteboard service").await?;
    let subscribe = client.set_change_notifications(true, GENERAL_PASTEBOARD, Some(policy()));
    match tokio::time::timeout(CALL_TIMEOUT, subscribe).await {
        Ok(Ok(())) => {}
        Ok(Err(error)) => {
            events.issue(format!("subscribing to pasteboard changes failed: {error}"));
            return Err(failure(&error));
        }
        Err(_) => return Err(("timeout", "subscribing to pasteboard changes timed out".to_string())),
    }
    Ok(tokio::spawn(run_changes(client, sink, shared)))
}

/// Delivers every push until the stream fails or the channel is closed; ends with the terminal event.
async fn run_changes(mut client: Client, sink: ChannelSink, shared: Arc<ChannelShared>) {
    let error = loop {
        match client.recv_push().await {
            Ok(snapshot) => {
                let event = json!({"kind": "element", "value": snapshot_json(&snapshot)});
                if !sink.deliver(&shared, &event) {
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

/// Reads the general pasteboard as a malloc'd JSON string (free with `trail_idevice_string_free`):
/// `{"ok":true,"pasteboard":{"changeCount":n|null,"itemCount":n,"types":[uti],"text":s|null,"textPromised":bool,
/// "promisedCount":n,"errorCount":n},"error":null}` or `{"ok":false,"error":{"kind":"unavailable|refused|timeout|
/// unsupported|other","message":"..."}}`. Items above 4 MiB or promised by their app are counted, never resolved.
/// Blocks (bounded to ~25 s). NULL only for a NULL handle.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_pasteboard_json(generation: *const TrailIDeviceGeneration) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    run_json(generation, ToolOp::PasteboardGet)
}

/// Replaces the general pasteboard with the UTF-8 `text` (at most 4 MiB). `{"ok":true,"error":null}` or an error as
/// `trail_idevice_generation_pasteboard_json`; an over-long or missing text is `rejected`. Blocks (bounded to
/// ~25 s). NULL only for a NULL handle.
///
/// # Safety
/// `generation` null or live; `text` a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_pasteboard_set_text_json(
    generation: *const TrailIDeviceGeneration,
    text: *const c_char,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let Some(text) = (unsafe { crate::tools::text(text) }) else {
        return into_c(rejected("the text must be a valid UTF-8 string"));
    };
    if text.len() > MAX_TEXT_BYTES {
        return into_c(rejected("the text is longer than 4 MiB"));
    }
    run_json(generation, ToolOp::PasteboardSetText { text: text.to_string() })
}

/// Opens the pasteboard change channel (`AUTONOTIFY`): `callback` receives, on the generation thread, one
/// `{"kind":"element","value":<snapshot as in trail_idevice_generation_pasteboard_json>}` per change the device
/// pushes, and a last `{"kind":"ended","error":null|{...}}`. Callback, `context` and close rules as for
/// `trail_idevice_generation_coredevice_stream_open`; end it with `trail_idevice_channel_close`. `*out_json` is
/// `{"ok":true,"error":null}` or an error. Returns NULL on failure. Blocks (bounded to ~25 s).
///
/// # Safety
/// `generation` null or live; `out_json` a valid pointer; `context` valid until `trail_idevice_channel_close`
/// returns, or until this call returns NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_pasteboard_changes_open(
    generation: *const TrailIDeviceGeneration,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    unsafe {
        open_event_channel(generation, callback, context, out_json, |sink, shared, reply| {
            ToolsCommand::OpenPasteboardChanges { sink, shared, reply }
        })
    }
}

#[cfg(test)]
mod tests {
    use idevice::core_device::{PasteboardEntry, PasteboardItem};

    use super::*;

    fn text_item(bytes: &[u8]) -> PasteboardItem {
        PasteboardItem {
            index: 0,
            types: vec!["public.utf8-plain-text".into(), "public.text".into()],
            data: vec![
                PasteboardEntry { uti: "public.utf8-plain-text".into(), payload: PasteboardPayload::Inline(bytes.to_vec()) },
                PasteboardEntry { uti: "public.text".into(), payload: PasteboardPayload::Inline(bytes.to_vec()) },
            ],
        }
    }

    #[test]
    fn an_inline_text_snapshot_reports_the_text_and_the_change_count() {
        let snapshot = PasteboardSnapshot {
            pasteboard_name: Some("general".into()),
            change_count: Some(42),
            items: vec![text_item(b"hello")],
        };
        let json = snapshot_json(&snapshot);
        assert_eq!(json["text"], "hello");
        assert_eq!(json["changeCount"], 42);
        assert_eq!(json["itemCount"], 1);
        assert_eq!(json["promisedCount"], 0);
        assert_eq!(json["textPromised"], false);
        assert_eq!(json["types"], json!(["public.utf8-plain-text", "public.text"]));
    }

    #[test]
    fn a_promised_item_is_counted_and_never_read() {
        let snapshot = PasteboardSnapshot {
            pasteboard_name: None,
            change_count: None,
            items: vec![PasteboardItem {
                index: 0,
                types: vec!["public.utf8-plain-text".into(), "public.png".into()],
                data: vec![
                    PasteboardEntry {
                        uti: "public.utf8-plain-text".into(),
                        payload: PasteboardPayload::Promised { size: Some(9_000_000) },
                    },
                    PasteboardEntry { uti: "public.png".into(), payload: PasteboardPayload::Error("gone".into()) },
                ],
            }],
        };
        let json = snapshot_json(&snapshot);
        assert_eq!(json["text"], Json::Null);
        assert_eq!(json["textPromised"], true);
        assert_eq!(json["promisedCount"], 1);
        assert_eq!(json["errorCount"], 1);
        assert_eq!(json["changeCount"], Json::Null);
    }

    #[test]
    fn an_empty_pasteboard_has_no_text_and_no_promise() {
        let snapshot = PasteboardSnapshot { pasteboard_name: None, change_count: Some(1), items: vec![] };
        let json = snapshot_json(&snapshot);
        assert_eq!(json["itemCount"], 0);
        assert_eq!(json["text"], Json::Null);
        assert_eq!(json["textPromised"], false);
    }
}
