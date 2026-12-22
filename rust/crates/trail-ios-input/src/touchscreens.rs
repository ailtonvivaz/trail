//! Wire vocabulary of the guest universal HID service's `connectedServices` listing, and the
//! Session-held listing of a multi-panel simulator's touchscreens.
//!
//! A `dtuhidd` touch names its touchscreen by `target`. Each touchscreen is listed as a
//! digitizer-page record (page 0x0D, usage 0x04) whose `_ServiceID` is `0x100 | screenID`, the
//! panel's CoreSimulator screen ID, beside its `displayUUID` (iPhone Duo: cover `LCD` 0x101,
//! inner `LCD-1` 0x103, `Resizable` 0x105), so `target = _ServiceID & 0xFF`. Target `0` is the
//! main-screen alias. Shapes derived from idb's
//! `FBSimulatorControl/CoreDevice/SimulatorTouchscreenProtocol.swift` (MIT, Meta).

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::dtuhid_channel::IosSimulatorDtuhidChannel;
use crate::native::{XpcObject, absolute_time};

pub(crate) const UNIVERSAL_HID_SERVICE: &str = "com.apple.coredevice.feature.remote.universalhidservice";
pub(crate) const MAIN_SCREEN_ALIAS: u64 = 0;

const TOUCHSCREEN_NAMESPACE: u64 = 0x100;
const MAXIMUM_SERVICES: usize = 256;

pub(crate) fn connected_services_request() -> XpcObject {
    let mut payload = XpcObject::dictionary();
    payload.set_value("connectedServices", XpcObject::dictionary());
    let mut message = XpcObject::dictionary();
    message.set_bool("isBarrier", false);
    message.set_value("payload", payload);
    message
}

fn malformed(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, message)
}

/// The explicit touch targets of every listed touchscreen; keyboards, buttons and other HID
/// services beside them are skipped.
pub(crate) fn targets(reply: &XpcObject) -> TrailResult<BTreeSet<u64>> {
    let services = reply
        .get("connectedServices")
        .filter(XpcObject::is_array)
        .ok_or_else(|| malformed("The HID service listing has no connected services."))?;
    let listed = services.elements();
    if listed.len() > MAXIMUM_SERVICES {
        return Err(malformed("The HID service listing is too large."));
    }
    let mut targets = BTreeSet::new();
    for service in listed {
        let unsigned = |key: &str| service.get(key).and_then(|value| value.unsigned());
        if unsigned("PrimaryUsagePage") != Some(0x0D) || unsigned("PrimaryUsage") != Some(0x04) {
            continue;
        }
        let service_id = unsigned("_ServiceID")
            .filter(|id| id & !0xFF == TOUCHSCREEN_NAMESPACE && id & 0xFF != MAIN_SCREEN_ALIAS)
            .ok_or_else(|| malformed("A listed touchscreen has no explicit target."))?;
        if !targets.insert(service_id & 0xFF) {
            return Err(malformed("Two touchscreens share one target."));
        }
    }
    Ok(targets)
}

/// The `_ServiceID` of the touchscreen a touch `target` names; the main-screen alias is `0x101`.
pub(crate) fn touchscreen_service_id(target: u64) -> u64 {
    TOUCHSCREEN_NAMESPACE | if target == MAIN_SCREEN_ALIAS { 1 } else { target }
}

/// One finger of a 0x09 report: `id` is the stream's finger identifier (0...9), `touching` is false
/// on the report that lifts it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct ReportContact {
    pub id: u8,
    pub x: f64,
    pub y: f64,
    pub touching: bool,
}

/// The 58 bytes of a digitizer report 0x09 for `contacts.len()` (1...5) contacts, normalized in the
/// digitizer's native space.
///
/// Layout (measured in MT0): `[0]=0x09 [1]=count [2]=0x05`; contact `i` at `3 + 5i` is
/// `0xC0 | id` while it touches (the bare `id` on the report that lifts it) then x, y as u16 LE
/// over `0...65535`; `[40 + i]` repeats `id`; a 6-byte LE timestamp at 44. `id` is the contact
/// identifier itself (`DigitizerContactIdentifiers`, `1...10`: VoiceOver ignores ids above 18, and
/// the guest drops those above 30); a finger keeps its id for as long as it is down.
///
/// # Panics
/// With no contact or more than five.
pub(crate) fn contacts_report_bytes(contacts: &[ReportContact], timestamp: u64) -> [u8; 58] {
    assert!((1..=5).contains(&contacts.len()), "A report carries 1...5 contacts.");
    let mut report = [0u8; 58];
    report[0] = 0x09;
    report[1] = contacts.len() as u8;
    report[2] = 0x05;
    for (index, contact) in contacts.iter().enumerate() {
        let identifier = contact.id;
        let slot = 3 + 5 * index;
        report[slot] = if contact.touching { 0xC0 | identifier } else { identifier };
        let scaled = |value: f64| (value.clamp(0.0, 1.0) * 65535.0).round() as u16;
        report[slot + 1..slot + 3].copy_from_slice(&scaled(contact.x).to_le_bytes());
        report[slot + 3..slot + 5].copy_from_slice(&scaled(contact.y).to_le_bytes());
        report[40 + index] = identifier;
    }
    report[44..50].copy_from_slice(&timestamp.to_le_bytes()[..6]);
    report
}

/// One `send` request carrying the report of [`contacts_report_bytes`].
pub(crate) fn contacts_report(contacts: &[ReportContact], service_id: u64) -> XpcObject {
    let report = contacts_report_bytes(contacts, absolute_time());
    let mut tuple = XpcObject::dictionary();
    tuple.set_data("_0", &report);
    tuple.set_uint64("_1", service_id);
    let mut payload = XpcObject::dictionary();
    payload.set_value("send", tuple);
    let mut message = XpcObject::dictionary();
    message.set_string("featureIdentifier", UNIVERSAL_HID_SERVICE);
    message.set_string("messageType", "Request");
    message.set_value("payload", payload);
    message
}

/// The target that names a panel's touchscreen, or `None` for an identity outside the namespace.
pub(crate) fn touchscreen_target(screen_id: i64) -> Option<u64> {
    u64::try_from(screen_id).ok().filter(|id| (1..=0xFF).contains(id))
}

/// Listed once per Session connection; a panel that is not in the cached listing re-lists once
/// before the touch is refused, so a touch never lands on a guessed touchscreen.
pub(crate) struct IosSimulatorTouchscreenDirectory {
    channel: Arc<dyn IosSimulatorDtuhidChannel>,
    timeout: Duration,
    listed: Mutex<Option<BTreeSet<u64>>>,
}

fn joined(targets: &BTreeSet<u64>) -> String {
    targets.iter().map(u64::to_string).collect::<Vec<_>>().join(",")
}

impl IosSimulatorTouchscreenDirectory {
    pub(crate) fn new(channel: Arc<dyn IosSimulatorDtuhidChannel>, timeout: Duration) -> Self {
        Self { channel, timeout, listed: Mutex::new(None) }
    }

    fn listed(&self) -> std::sync::MutexGuard<'_, Option<BTreeSet<u64>>> {
        self.listed.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) async fn prepare(&self) -> TrailResult<()> {
        if self.listed().is_some() {
            return Ok(());
        }
        self.refresh().await?;
        Ok(())
    }

    pub(crate) async fn target(&self, screen_id: i64) -> TrailResult<u64> {
        let target = touchscreen_target(screen_id).ok_or_else(|| {
            malformed("The lit panel has no touchscreen identity.").detail("screenId", screen_id.to_string())
        })?;
        if self.listed().as_ref().is_some_and(|listed| listed.contains(&target)) {
            return Ok(target);
        }
        let refreshed = self.refresh().await?;
        if !refreshed.contains(&target) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The lit panel's touchscreen is not connected.",
            )
            .retryable(true)
            .detail("cause", "touchscreen_unlisted")
            .detail("screenId", screen_id.to_string())
            .detail("listed", joined(&refreshed)));
        }
        Ok(target)
    }

    pub(crate) fn close(&self) {
        self.channel.cancel();
    }

    async fn refresh(&self) -> TrailResult<BTreeSet<u64>> {
        let reply = self.channel.request(connected_services_request(), self.timeout).await?;
        let targets = targets(&reply)?;
        *self.listed() = Some(targets.clone());
        LOG.debug("dtuhidd touchscreens listed", &[("targets", LogValue::private(joined(&targets)))]);
        Ok(targets)
    }
}
