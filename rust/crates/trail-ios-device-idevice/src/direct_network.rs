//! The endpoint registry and the heartbeat presence of the direct Wi-Fi path.

use std::sync::{Arc, mpsc};

use serde_json::Value;
use trail_ios_device_link::{
    IosDirectNetworkFailure, IosDirectNetworkTransport, IosPresenceCallback, IosPresenceEvent, IosPresenceHandle,
};
use trail_logging::LogValue;

use crate::TrailIdeviceLibrary;
use crate::native::{self, NativePresence, PresenceHandler};

#[derive(Debug, Clone, Copy, Default)]
pub struct IdeviceDirectNetworkTransport;

fn check_library() -> Result<(), IosDirectNetworkFailure> {
    if TrailIdeviceLibrary::is_compatible() {
        Ok(())
    } else {
        Err(IosDirectNetworkFailure::new("The physical device library has an unexpected version."))
    }
}

impl IosDirectNetworkTransport for IdeviceDirectNetworkTransport {
    fn set_endpoint(&self, udid: &str, ip: &str, pair_record: &[u8]) -> Result<(), IosDirectNetworkFailure> {
        check_library()?;
        let json = native::set_direct_endpoint(udid, ip, pair_record)
            .ok_or_else(|| IosDirectNetworkFailure::new("The library refused the endpoint arguments."))?;
        failure(&json).map_or(Ok(()), Err)
    }

    fn clear_endpoint(&self, udid: &str) {
        native::clear_direct_endpoint(udid);
    }

    fn open_presence(
        &self,
        udid: &str,
        on_event: IosPresenceCallback,
    ) -> Result<Arc<dyn IosPresenceHandle>, IosDirectNetworkFailure> {
        check_library()?;
        // The library calls back on its own thread and must not be blocked: events hop to a thread that hands
        // them over in order. It ends with the handle, when the sender goes.
        let (sender, receiver) = mpsc::channel::<IosPresenceEvent>();
        std::thread::Builder::new()
            .name("trail-ios-presence-events".into())
            .spawn(move || receiver.into_iter().for_each(|event| on_event(event)))
            .map_err(|error| {
                crate::LIBRARY_LOG.debug("the presence events could not start", &[("error", LogValue::error(&error))]);
                IosDirectNetworkFailure::new("The heartbeat could not start.")
            })?;
        let handler: PresenceHandler = Box::new(move |kind, json| {
            if let Some(event) = event(kind, json)
                && sender.send(event).is_err()
            {
                crate::LIBRARY_LOG.debug("a presence event found nobody to receive it", &[]);
            }
        });
        let presence = NativePresence::open(udid, handler).map_err(|json| {
            json.and_then(|json| failure(&json))
                .unwrap_or_else(|| IosDirectNetworkFailure::new("The heartbeat could not start."))
        })?;
        Ok(Arc::new(PresenceHandle(presence)))
    }
}

struct PresenceHandle(NativePresence);

impl IosPresenceHandle for PresenceHandle {
    /// Returns once the library's thread ended; no callback fires afterwards (events already queued may still run).
    fn close(&self) {
        self.0.close();
    }
}

/// `{"ok":false,"error":{"kind":...,"message":...}}` as a failure; `None` for `{"ok":true,...}`.
fn failure(json: &[u8]) -> Option<IosDirectNetworkFailure> {
    let Ok(object @ Value::Object(_)) = serde_json::from_slice::<Value>(json) else {
        return Some(IosDirectNetworkFailure::new("The library answered something unreadable."));
    };
    if object["ok"].as_bool() == Some(true) {
        return None;
    }
    let message = object["error"]["message"].as_str().unwrap_or("The library refused the request.");
    Some(IosDirectNetworkFailure::new(message))
}

fn event(kind: i32, json: &[u8]) -> Option<IosPresenceEvent> {
    let object: Value = serde_json::from_slice(json).unwrap_or_default();
    match kind {
        native::PRESENCE_EVENT_ALIVE => {
            Some(IosPresenceEvent::Alive { interval_seconds: object["interval"].as_i64().unwrap_or(0) })
        }
        native::PRESENCE_EVENT_LOST => Some(IosPresenceEvent::Lost {
            reason: object["reason"].as_str().unwrap_or("connection").to_owned(),
            message: object["message"].as_str().unwrap_or("").to_owned(),
        }),
        _ => None,
    }
}
