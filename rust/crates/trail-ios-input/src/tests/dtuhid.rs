use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::dtuhid_channel::IosSimulatorDtuhidChannel;
use crate::dtuhid_connection::{IosSimulatorDtuhidConnection, IosSimulatorDtuhidTiming};
use crate::dtuhid_wire::{self as wire, ButtonState, ConsumerButton, ContactPhase, Edge};
use crate::native::XpcObject;
use crate::touchscreens::{self, IosSimulatorTouchscreenDirectory};

const FAST: IosSimulatorDtuhidTiming = IosSimulatorDtuhidTiming {
    liveness_timeout: Duration::from_millis(1),
    activation_tail: Duration::ZERO,
    retry_backoff: Duration::ZERO,
    attempts: 3,
};

struct FakeChannel {
    failures_left: AtomicUsize,
    requests: AtomicUsize,
    activated: AtomicBool,
    replies: Mutex<Vec<XpcObject>>,
}

impl FakeChannel {
    fn new(failures: usize) -> Arc<Self> {
        Self::replying(failures, Vec::new())
    }

    fn replying(failures: usize, replies: Vec<XpcObject>) -> Arc<Self> {
        Arc::new(Self {
            failures_left: AtomicUsize::new(failures),
            requests: AtomicUsize::new(0),
            activated: AtomicBool::new(false),
            replies: Mutex::new(replies),
        })
    }

    fn requests(&self) -> usize {
        self.requests.load(Ordering::SeqCst)
    }

    fn interrupt(&self) {
        self.activated.store(false, Ordering::SeqCst);
    }
}

#[async_trait]
impl IosSimulatorDtuhidChannel for FakeChannel {
    fn send(&self, _message: &XpcObject) -> TrailResult<()> {
        Ok(())
    }

    async fn send_barrier(&self) {}

    async fn request(&self, _message: XpcObject, _timeout: Duration) -> TrailResult<XpcObject> {
        let index = self.requests.fetch_add(1, Ordering::SeqCst);
        let failing = self.failures_left.fetch_update(Ordering::SeqCst, Ordering::SeqCst, |left| left.checked_sub(1));
        if failing.is_ok() {
            return Err(TrailError::new(TrailErrorCode::Timeout, "No reply.").retryable(true));
        }
        let replies = self.replies.lock().unwrap();
        Ok(replies.get(index.min(replies.len().saturating_sub(1))).cloned().unwrap_or_else(XpcObject::dictionary))
    }

    fn needs_reactivation(&self) -> bool {
        !self.activated.load(Ordering::SeqCst)
    }

    fn mark_activated(&self) {
        self.activated.store(true, Ordering::SeqCst);
    }

    fn cancel(&self) {}
}

fn get(object: &XpcObject, key: &str) -> XpcObject {
    object.get(key).unwrap_or_else(|| panic!("no {key}"))
}

fn unsigned(object: &XpcObject, key: &str) -> u64 {
    get(object, key).unsigned().unwrap()
}

#[test]
fn a_touch_carries_the_digitizer_envelope_with_uint64_phase_and_double_coordinates() {
    let message = wire::touch(0.25, 0.75, ContactPhase::Position, Edge::default(), 0);

    assert_eq!(get(&message, "messageType").string(), "IndigoDigitizerEvent");
    assert_eq!(get(&message, "featureIdentifier").string(), wire::DIGITIZER_SERVICE);
    assert!(!get(&message, "isBarrier").boolean());
    let payload = get(&message, "payload");
    assert_eq!(unsigned(&payload, "eventType"), 1);
    assert_eq!(unsigned(&payload, "target"), 0);
    let point = get(&payload, "pointOne");
    assert!(get(&point, "x").is_double());
    assert_eq!(get(&point, "x").double(), 0.25);
    assert_eq!(get(&point, "y").double(), 0.75);
    assert!(payload.get("pointTwo").is_none());
}

#[test]
fn home_is_the_consumer_menu_usage_with_a_one_based_button_state() {
    let message = wire::button(ConsumerButton::HOME, ButtonState::Down);

    assert_eq!(get(&message, "messageType").string(), "IndigoButtonEvent");
    let payload = get(&message, "payload");
    assert_eq!(unsigned(&payload, "usagePage"), 0x0C);
    assert_eq!(unsigned(&payload, "usageCode"), 0x40);
    assert_eq!(unsigned(&payload, "state"), 1);
    assert_eq!(ButtonState::Up as u64, 2);
}

#[test]
fn the_liveness_probe_is_a_barrier_key_event_the_guest_never_sees() {
    let message = wire::liveness_probe();

    assert_eq!(get(&message, "messageType").string(), "IndigoKeyboardButtonEvent");
    assert!(get(&message, "isBarrier").boolean());
    assert_eq!(unsigned(&get(&message, "payload"), "usageCode"), 0);
}

#[tokio::test]
async fn activation_proves_liveness_once_and_is_free_while_the_peer_stays() {
    let channel = FakeChannel::new(0);
    let connection = IosSimulatorDtuhidConnection::new(channel.clone(), FAST);

    connection.activate_if_needed().await.unwrap();
    connection.activate_if_needed().await.unwrap();

    assert_eq!(channel.requests(), 1);
}

#[tokio::test]
async fn each_released_chord_needs_a_fresh_reply_from_the_active_guest() {
    let channel = FakeChannel::new(0);
    let connection = IosSimulatorDtuhidConnection::new(channel.clone(), FAST);
    connection.activate_if_needed().await.unwrap();
    connection.confirm_key_release().await.unwrap();
    connection.confirm_key_release().await.unwrap();
    assert_eq!(channel.requests(), 3);
    channel.interrupt();
    let error = connection.confirm_key_release().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(channel.requests(), 3);
}

#[tokio::test]
async fn a_missing_reply_after_key_up_is_uncertain_without_another_probe_or_key() {
    let channel = FakeChannel::new(1);
    channel.mark_activated();
    let connection = IosSimulatorDtuhidConnection::new(channel.clone(), FAST);
    let error = connection.confirm_key_release().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(channel.requests(), 1);
}

#[tokio::test]
async fn a_peer_that_went_away_is_re_proven_before_the_next_event() {
    let channel = FakeChannel::new(0);
    let connection = IosSimulatorDtuhidConnection::new(channel.clone(), FAST);

    connection.activate_if_needed().await.unwrap();
    channel.interrupt();
    connection.activate_if_needed().await.unwrap();

    assert_eq!(channel.requests(), 2);
}

#[tokio::test]
async fn an_unanswered_probe_is_retried_then_reported_as_not_ready() {
    let recovering = FakeChannel::new(2);
    IosSimulatorDtuhidConnection::new(recovering.clone(), FAST).activate_if_needed().await.unwrap();
    assert_eq!(recovering.requests(), 3);

    let dead = FakeChannel::new(usize::MAX);
    let error = IosSimulatorDtuhidConnection::new(dead.clone(), FAST).activate_if_needed().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.details.iter().any(|detail| detail.value == "dtuhidd_unresponsive"));
    assert_eq!(dead.requests(), 3);
}

#[test]
fn a_touch_names_its_touchscreen_target() {
    let message = wire::touch(0.5, 0.5, ContactPhase::Start, Edge::default(), 3);
    let payload = get(&message, "payload");
    assert_eq!(unsigned(&payload, "target"), 3);
    assert_eq!(unsigned(&payload, "eventType"), 0);
}

// Measured on the iPhone Duo (iOS 27.2): an unmarked bottom swipe stays in the app, a
// bottom-marked one goes Home.
#[test]
fn a_contact_starting_on_a_screen_edge_carries_its_edge_bits_others_none() {
    assert_eq!(Edge::starting_at(0.5, 0.995), Edge::BOTTOM);
    assert_eq!(Edge::starting_at(0.5, 0.005), Edge::TOP);
    assert_eq!(Edge::starting_at(0.005, 0.5), Edge::LEFT);
    assert_eq!(Edge::starting_at(0.995, 0.995), Edge(Edge::RIGHT.0 | Edge::BOTTOM.0));
    assert_eq!(Edge::starting_at(0.5, 0.95), Edge::default());
    let message = wire::touch(0.5, 0.995, ContactPhase::Start, Edge::BOTTOM, 0);
    assert_eq!(unsigned(&get(&message, "payload"), "edge"), 0x01);
}

#[test]
fn the_touchscreen_listing_asks_for_connected_services() {
    let message = touchscreens::connected_services_request();
    assert!(!get(&message, "isBarrier").boolean());
    assert!(get(&get(&message, "payload"), "connectedServices").is_dictionary());
}

fn service(page: u64, usage: u64, service_id: u64) -> XpcObject {
    let mut service = XpcObject::dictionary();
    service.set_uint64("PrimaryUsagePage", page);
    service.set_uint64("PrimaryUsage", usage);
    service.set_uint64("_ServiceID", service_id);
    service.set_string("displayUUID", &format!("display-{service_id}"));
    service
}

fn touchscreen(service_id: u64) -> XpcObject {
    service(0x0D, 0x04, service_id)
}

fn listing(services: &[XpcObject]) -> XpcObject {
    let mut reply = XpcObject::dictionary();
    reply.set_value("connectedServices", XpcObject::array(services));
    reply
}

fn duo_listing() -> XpcObject {
    listing(&[service(0x01, 0x06, 0x200), touchscreen(0x101), touchscreen(0x103), touchscreen(0x105)])
}

#[test]
fn touchscreen_targets_are_the_listed_digitizer_services_screen_ids() {
    let targets = touchscreens::targets(&duo_listing()).unwrap();
    assert_eq!(targets.into_iter().collect::<Vec<_>>(), [1, 3, 5]);
}

#[test]
fn a_touchscreen_outside_the_explicit_namespace_or_listed_twice_is_malformed() {
    for reply in [
        listing(&[touchscreen(0x100)]),
        listing(&[touchscreen(0x203)]),
        listing(&[touchscreen(0x103), touchscreen(0x103)]),
        XpcObject::dictionary(),
    ] {
        assert!(touchscreens::targets(&reply).is_err());
    }
    assert_eq!(touchscreens::touchscreen_target(0), None);
    assert_eq!(touchscreens::touchscreen_target(0x100), None);
    assert_eq!(touchscreens::touchscreen_target(3), Some(3));
}

#[tokio::test]
async fn a_listed_panel_resolves_from_the_cached_listing() {
    let channel = FakeChannel::replying(0, vec![duo_listing()]);
    let directory = IosSimulatorTouchscreenDirectory::new(channel.clone(), Duration::from_millis(1));

    directory.prepare().await.unwrap();
    assert_eq!(directory.target(3).await.unwrap(), 3);
    assert_eq!(directory.target(1).await.unwrap(), 1);

    assert_eq!(channel.requests(), 1);
}

#[tokio::test]
async fn a_panel_missing_from_the_listing_re_lists_once_then_fails_typed() {
    let late = FakeChannel::replying(0, vec![listing(&[touchscreen(0x101)]), duo_listing()]);
    let directory = IosSimulatorTouchscreenDirectory::new(late.clone(), Duration::from_millis(1));
    directory.prepare().await.unwrap();
    assert_eq!(directory.target(3).await.unwrap(), 3);
    assert_eq!(late.requests(), 2);

    let absent = FakeChannel::replying(0, vec![listing(&[touchscreen(0x101)])]);
    let missing = IosSimulatorTouchscreenDirectory::new(absent.clone(), Duration::from_millis(1));
    let error = missing.target(3).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.details.iter().any(|detail| detail.value == "touchscreen_unlisted"));
    assert_eq!(absent.requests(), 1);
}

#[test]
fn a_contacts_report_request_carries_the_report_and_the_service() {
    let contact = touchscreens::ReportContact { id: 1, x: 0.0, y: 0.0, touching: true };
    let message = touchscreens::contacts_report(&[contact], touchscreens::touchscreen_service_id(0));
    assert_eq!(get(&message, "messageType").string(), "Request");
    assert_eq!(get(&message, "featureIdentifier").string(), touchscreens::UNIVERSAL_HID_SERVICE);
    let send = get(&get(&message, "payload"), "send");
    assert_eq!(get(&send, "_0").data().len(), 58);
    assert_eq!(unsigned(&send, "_1"), 0x101);
}
