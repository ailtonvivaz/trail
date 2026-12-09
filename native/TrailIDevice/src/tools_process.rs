//! The process-termination channel (ABI 9): one pending `monitorprocesstermination` invocation on its own
//! `appservice` connection. The device answers once, when the process ends; there is no call timeout (the
//! ordinary `coredevice_invoke` is bounded to 20 s and drops the link when it expires), so the channel lives until
//! the answer, a link failure, or `trail_idevice_channel_close` (which aborts the pending invoke).
//!
//! Events: `{"kind":"element","value":{"pid":N,"terminatingSignal":N|null,"wasCoreDumpCreated":bool|null,
//! "exitCode":N|null}}` once, then `{"kind":"ended","error":null|{"kind":...,"message":...}}`. A close before the
//! answer delivers nothing. The wire answer is `{"status":{"wasCoreDumpCreated":false,"terminatingSignal":9}}`
//! (recorded on a physical iPhone); the exit code is not part of it, so it is always `null` today.

use std::ffi::{c_char, c_void};
use std::sync::Arc;

use idevice::core_device::CoreDeviceServiceClient;
use idevice::{IdeviceError, ReadWrite};
use serde_json::{Value as Json, json};

use crate::generation::TrailIDeviceGeneration;
use crate::tools::{
    ChannelShared, ChannelSink, ToolsCommand, TrailIDeviceChannel, TrailIDeviceChannelCallback, PlistTooDeep, failure, plist_json,
};
use crate::tools_channel::open_event_channel;

pub(crate) type Client = CoreDeviceServiceClient<Box<dyn ReadWrite>>;

pub(crate) const SERVICE: &str = "com.apple.coredevice.appservice";
const FEATURE: &str = "com.apple.coredevice.feature.monitorprocesstermination";

/// The invoke input: `{"processToken":{"processIdentifier":pid}}`.
fn input(pid: u32) -> plist::Dictionary {
    let mut token = plist::Dictionary::new();
    token.insert("processIdentifier".to_string(), plist::Value::Integer(u64::from(pid).into()));
    let mut input = plist::Dictionary::new();
    input.insert("processToken".to_string(), plist::Value::Dictionary(token));
    input
}

/// The event value of a termination answer (testable without a device). The status may sit at the top of the
/// answer or under `CoreDevice.output`; a missing field is `null`, never a guess.
pub(crate) fn termination_json(pid: u32, answer: &plist::Value) -> Result<Json, PlistTooDeep> {
    let answer = plist_json(answer)?;
    let status = answer
        .get("status")
        .or_else(|| answer.get("CoreDevice.output").and_then(|output| output.get("status")))
        .cloned()
        .unwrap_or(Json::Null);
    let field = |name: &str| status.get(name).cloned().unwrap_or(Json::Null);
    Ok(json!({
        "pid": pid,
        "terminatingSignal": field("terminatingSignal"),
        "wasCoreDumpCreated": field("wasCoreDumpCreated"),
        "exitCode": field("exitCode"),
    }))
}

/// Delivers the outcome of the pending invoke: the one element, then `ended`. Nothing when the channel was closed.
pub(crate) fn finish(
    pid: u32,
    outcome: Result<plist::Value, IdeviceError>,
    sink: &ChannelSink,
    shared: &ChannelShared,
) {
    match outcome {
        Ok(answer) => match termination_json(pid, &answer) {
            Ok(value) => {
                if !sink.deliver(shared, &json!({"kind": "element", "value": value})) {
                    return;
                }
                sink.deliver(shared, &json!({"kind": "ended", "error": Json::Null}));
            }
            Err(too_deep) => {
                let (kind, message) = too_deep.failure();
                sink.deliver(shared, &json!({"kind": "ended", "error": {"kind": kind, "message": message}}));
            }
        },
        Err(error) => {
            let (kind, message) = failure(&error);
            sink.deliver(shared, &json!({"kind": "ended", "error": {"kind": kind, "message": message}}));
        }
    }
}

/// The channel task: the single pending invoke, no timeout.
pub(crate) async fn run(mut client: Client, pid: u32, sink: ChannelSink, shared: Arc<ChannelShared>) {
    let outcome = client.invoke_with_plist(FEATURE, input(pid)).await;
    finish(pid, outcome, &sink, &shared);
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Opens the termination channel of `pid`: `callback` receives, on the generation thread, one
/// `{"kind":"element","value":{"pid":N,"terminatingSignal":N|null,"wasCoreDumpCreated":bool|null,
/// "exitCode":N|null}}` when the process ends, then `{"kind":"ended","error":null|{"kind":...,"message":...}}`.
/// One `appservice` connection per channel, no call timeout; closing before the termination delivers nothing.
/// Callback, `context` and close rules as for `trail_idevice_generation_coredevice_stream_open`; end it with
/// `trail_idevice_channel_close`. `*out_json` is `{"ok":true,"error":null}` or an error. Returns NULL on failure.
/// Blocks (bounded to ~10 s: the connection, not the wait for the process).
///
/// # Safety
/// `generation` null or live; `out_json` a valid pointer; `context` valid until `trail_idevice_channel_close`
/// returns, or until this call returns NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_process_termination_open(
    generation: *const TrailIDeviceGeneration,
    pid: u32,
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
            ToolsCommand::OpenProcessTermination { pid, sink, shared, reply }
        })
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;

    static EVENTS: Mutex<Vec<String>> = Mutex::new(Vec::new());

    unsafe extern "C" fn record(_context: *mut c_void, event: *const c_char) {
        let text = unsafe { std::ffi::CStr::from_ptr(event) }.to_string_lossy().into_owned();
        EVENTS.lock().unwrap().push(text);
    }

    fn recorded_answer() -> plist::Value {
        let mut status = plist::Dictionary::new();
        status.insert("wasCoreDumpCreated".to_string(), plist::Value::Boolean(false));
        status.insert("terminatingSignal".to_string(), plist::Value::Integer(9.into()));
        let mut answer = plist::Dictionary::new();
        answer.insert("status".to_string(), plist::Value::Dictionary(status));
        plist::Value::Dictionary(answer)
    }

    #[test]
    fn the_recorded_answer_becomes_the_event_value() {
        let value = termination_json(4242, &recorded_answer()).unwrap();
        assert_eq!(
            value,
            json!({"pid": 4242, "terminatingSignal": 9, "wasCoreDumpCreated": false, "exitCode": null})
        );
    }

    fn status_answer(entries: &[(&str, plist::Value)]) -> plist::Value {
        let mut status = plist::Dictionary::new();
        for (key, value) in entries {
            status.insert((*key).to_string(), value.clone());
        }
        let mut answer = plist::Dictionary::new();
        answer.insert("status".to_string(), plist::Value::Dictionary(status));
        plist::Value::Dictionary(answer)
    }

    /// On an iPhone 17 Pro (iOS 27.3): closing the app in the App Switcher is a clean exit (code 0, no
    /// signal); a bad memory access is SIGSEGV without a core dump.
    #[test]
    fn the_recorded_app_switcher_and_crash_answers() {
        let closed = status_answer(&[
            ("wasCoreDumpCreated", plist::Value::Boolean(false)),
            ("exitCode", plist::Value::Integer(0.into())),
        ]);
        assert_eq!(
            termination_json(1979, &closed).unwrap(),
            json!({"pid": 1979, "terminatingSignal": null, "wasCoreDumpCreated": false, "exitCode": 0})
        );
        let crashed = status_answer(&[
            ("wasCoreDumpCreated", plist::Value::Boolean(false)),
            ("terminatingSignal", plist::Value::Integer(11.into())),
        ]);
        assert_eq!(
            termination_json(1981, &crashed).unwrap(),
            json!({"pid": 1981, "terminatingSignal": 11, "wasCoreDumpCreated": false, "exitCode": null})
        );
    }

    #[test]
    fn an_answer_without_status_leaves_every_field_null() {
        let value = termination_json(7, &plist::Value::Dictionary(plist::Dictionary::new())).unwrap();
        assert_eq!(value, json!({"pid": 7, "terminatingSignal": null, "wasCoreDumpCreated": null, "exitCode": null}));
    }

    #[test]
    fn the_input_carries_the_process_token() {
        let input = plist_json(&plist::Value::Dictionary(input(31))).unwrap();
        assert_eq!(input, json!({"processToken": {"processIdentifier": 31}}));
    }

    #[test]
    fn a_finished_invoke_delivers_the_element_then_ended_and_a_closed_channel_nothing() {
        // One test body: the recorder is process-global.
        EVENTS.lock().unwrap().clear();
        let sink = ChannelSink::new(Some(record), std::ptr::null_mut());
        let shared = ChannelShared::new();
        finish(5, Ok(recorded_answer()), &sink, &shared);
        let events: Vec<Json> =
            EVENTS.lock().unwrap().iter().map(|text| serde_json::from_str(text).unwrap()).collect();
        assert_eq!(events.len(), 2);
        assert_eq!(events[0]["kind"], "element");
        assert_eq!(events[0]["value"]["terminatingSignal"], 9);
        assert_eq!(events[1], json!({"kind": "ended", "error": null}));

        EVENTS.lock().unwrap().clear();
        let closed = ChannelShared::new();
        closed.close_for_test();
        finish(5, Ok(recorded_answer()), &sink, &closed);
        finish(5, Err(IdeviceError::DeviceNotFound), &sink, &closed);
        assert!(EVENTS.lock().unwrap().is_empty());

        let open = ChannelShared::new();
        finish(5, Err(IdeviceError::DeviceNotFound), &sink, &open);
        let events = EVENTS.lock().unwrap();
        assert_eq!(events.len(), 1);
        let ended: Json = serde_json::from_str(&events[0]).unwrap();
        assert_eq!(ended["kind"], "ended");
        assert_eq!(ended["error"]["kind"], "unavailable");
    }
}
