//! Input of a physical iPhone (I1-e, I1-g) over the generation's tunnel: touch through the
//! `universalhidservice` RemoteXPC service (`mainTouchscreen` surface, single contact in 0..65535 panel
//! units); hardware buttons and keyboard keys through Indigo (`com.apple.coredevice.hid.indigo`); the
//! device orientation (read and turn by 90 degrees) through `com.apple.coredevice.devicecontrol`.
//!
//! No media session is involved: touch works without any displayservice stream, and a media session
//! holds the iPhone microphone. The service is connected lazily on the first touch and reconnected once
//! when the link under it is cut. Like the media actor, the HID actor is its own future polled beside the
//! generation's serve loop, so a slow or hung send never starves pings or the lock monitor.

use std::collections::BTreeSet;
use std::ffi::c_char;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use idevice::core_device::{
    ButtonState, DIGITIZER_SURFACE_MAIN_TOUCHSCREEN, DigitizerEdge, DigitizerEventType, DigitizerTarget, HidError,
    IndigoHidClient, KeyboardServiceConfiguration, KeyboardUsage, Orientation, OrientationServiceClient, OrientationState, RotationDirection, TouchEvent,
    TouchPoint, UniversalHidServiceClient,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use idevice::{ReadWrite, RsdService};
use tokio::sync::{mpsc, oneshot};

use crate::generation::{EventSink, Failure, Request, TrailIDeviceGeneration, TunnelProbe, submit};
use crate::json_string;
use crate::tools::{Probed, drops_link, probed_error_value};

/// Budget of one touch, button or key edge: connecting the service when needed plus the send itself. A
/// send that outlives it has an unknown outcome (the report may have been written).
const TOUCH_TIMEOUT: Duration = Duration::from_secs(2);
/// Budget of one orientation read or turn (a request with an answer).
const ORIENTATION_TIMEOUT: Duration = Duration::from_secs(5);
/// Budget of one key chord: attaching the virtual keyboard when it is not up yet (800 ms), then 2n reports
/// 60 ms apart. A chord that outlives it was cut after some report was possibly written (outcome unknown).
const KEY_CHORD_TIMEOUT: Duration = Duration::from_secs(5);
/// How long the device needs to attach a virtual keyboard after `create_keyboard_service` before it reads
/// reports from it (proven on hardware; shorter and the first chord is lost). Only waited right after creation.
const KEYBOARD_ATTACH_WAIT: Duration = Duration::from_millis(800);
/// How long the virtual keyboard stays attached after its last chord. While it is attached iOS takes it for a
/// hardware keyboard and hides the one on screen, so it goes soon; the next chord attaches it again.
const KEYBOARD_IDLE: Duration = Duration::from_secs(5);
/// Pause between two reports of one chord, so VoiceOver sees the modifiers before the key. Not after the last.
/// Measured on iPad iOS 26: 60, 30, 20, 10, 5, 2 and 0 ms all read every chord; 10 ms keeps a
/// margin and makes a three-key chord ~40 ms (60 ms made it ~300 ms, slower than the touch gesture).
const KEY_CHORD_STEP: Duration = Duration::from_millis(10);
/// Budget of the best-effort release of a cut chord.
const KEY_RELEASE_TIMEOUT: Duration = Duration::from_millis(500);
/// Most keys in one chord (modifiers included).
const MAX_CHORD_KEYS: usize = 6;

pub const BUTTON_STATE_DOWN: i32 = 0;
pub const BUTTON_STATE_UP: i32 = 1;
pub const BUTTON_STATE_CANCEL: i32 = 2;

pub const ORIENTATION_READ: i32 = 0;
pub const ORIENTATION_TURN_LEFT: i32 = 1;
pub const ORIENTATION_TURN_RIGHT: i32 = 2;
/// Set the orientation in one request (`changeOrientation`, what `devicectl device orientation set` sends).
pub const ORIENTATION_SET_PORTRAIT: i32 = 3;
pub const ORIENTATION_SET_PORTRAIT_UPSIDE_DOWN: i32 = 4;
pub const ORIENTATION_SET_LANDSCAPE_LEFT: i32 = 5;
pub const ORIENTATION_SET_LANDSCAPE_RIGHT: i32 = 6;

pub const EDGE_NONE: i32 = 0;
pub const EDGE_TOP: i32 = 1;
pub const EDGE_LEFT: i32 = 2;
pub const EDGE_BOTTOM: i32 = 3;
pub const EDGE_RIGHT: i32 = 4;

pub const TOUCH_PHASE_DOWN: i32 = 0;
pub const TOUCH_PHASE_MOVE: i32 = 1;
pub const TOUCH_PHASE_UP: i32 = 2;
pub const TOUCH_PHASE_CANCEL: i32 = 3;

type Client = UniversalHidServiceClient<Box<dyn ReadWrite>>;
type Indigo = IndigoHidClient<Box<dyn ReadWrite>>;
type DeviceControl = OrientationServiceClient<Box<dyn ReadWrite>>;

/// One contact in a multi-touch HID frame (C ABI, report `0x09` variant A).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TrailIDeviceTouchContact {
    pub id: u8,
    pub touching: bool,
    pub x: u16,
    pub y: u16,
}

/// One validated contact of a multi-touch HID frame for the HID actor.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct MultiTouchContact {
    pub id: u8,
    pub touching: bool,
    pub x: u16,
    pub y: u16,
}

/// One input request for the HID actor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum HidAction {
    Touch(TouchEvent),
    MultiTouch(Vec<MultiTouchContact>),
    /// One edge of a button: HID usage page and usage (Consumer 0x0C for Home, Lock and volume).
    Button { page: u16, usage: u16, state: ButtonState },
    /// One edge of a keyboard key (HID keyboard page 0x07 usage).
    Key { usage: u16, state: ButtonState },
    /// Reads the orientation, turns the device 90 degrees, or sets it to a held orientation.
    Orientation(OrientationAsk),
    /// One sample of an Indigo digitizer drag (a system edge gesture when `edge` is not `None`), at a point in
    /// 0..65535 panel units.
    Edge { phase: DigitizerEventType, point: TouchPoint, edge: DigitizerEdge },
    /// A chord on the Universal Control virtual keyboard (the one path VoiceOver reads from the host on iOS 26):
    /// every key down in order, then every key up in reverse. Validated by `chord_usages`.
    KeyChord(Vec<KeyboardUsage>),
}

impl HidAction {
    /// Whether the action detaches the virtual keyboard first: a finger that goes down may open the keyboard on
    /// screen, which iOS hides while a hardware one is attached. VoiceOver's own gestures are `MultiTouch`.
    fn detaches_keyboard(&self) -> bool {
        matches!(self, HidAction::Touch(TouchEvent::Down(_)))
    }
}

/// What a completed request answers.
#[derive(Debug)]
pub(crate) enum HidReply {
    Sent,
    /// When the successful contact report was submitted to the connected HID service.
    Contact(Instant),
    Orientation(OrientationState),
}

/// One request for the HID actor; the answer comes when the send completed.
pub(crate) struct TouchCommand {
    pub(crate) action: HidAction,
    pub(crate) reply: oneshot::Sender<Result<HidReply, Probed>>,
}

/// What the generation's serve loop sends the HID actor.
pub(crate) enum HidMsg {
    Touch(TouchCommand),
    /// The tunnel is gone: answer every touch `unavailable` from now on.
    TunnelLost,
}

/// The touch event of a wire phase, or `None` for an unknown phase.
pub(crate) fn touch_event(phase: i32, x: u16, y: u16) -> Option<TouchEvent> {
    let point = TouchPoint::new(x, y);
    match phase {
        TOUCH_PHASE_DOWN => Some(TouchEvent::Down(point)),
        TOUCH_PHASE_MOVE => Some(TouchEvent::Move(point)),
        TOUCH_PHASE_UP => Some(TouchEvent::Up(point)),
        TOUCH_PHASE_CANCEL => Some(TouchEvent::Cancel),
        _ => None,
    }
}

/// The button state of a wire value, or `None` for an unknown one.
pub(crate) fn button_state(raw: i32) -> Option<ButtonState> {
    match raw {
        BUTTON_STATE_DOWN => Some(ButtonState::Down),
        BUTTON_STATE_UP => Some(ButtonState::Up),
        BUTTON_STATE_CANCEL => Some(ButtonState::Canceled),
        _ => None,
    }
}

/// The digitizer phase of a wire value (0 start, 1 move, 2 end), or `None` for an unknown one.
pub(crate) fn digitizer_phase(raw: i32) -> Option<DigitizerEventType> {
    match raw {
        TOUCH_PHASE_DOWN => Some(DigitizerEventType::Start),
        TOUCH_PHASE_MOVE => Some(DigitizerEventType::Position),
        TOUCH_PHASE_UP => Some(DigitizerEventType::End),
        _ => None,
    }
}

/// The screen edge of a wire value, or `None` for an unknown one.
pub(crate) fn digitizer_edge(raw: i32) -> Option<DigitizerEdge> {
    match raw {
        EDGE_NONE => Some(DigitizerEdge::None),
        EDGE_TOP => Some(DigitizerEdge::Top),
        EDGE_LEFT => Some(DigitizerEdge::Left),
        EDGE_BOTTOM => Some(DigitizerEdge::Bottom),
        EDGE_RIGHT => Some(DigitizerEdge::Right),
        _ => None,
    }
}

/// A panel point (0..65535) as the digitizer's normalized 0…1 point.
pub(crate) fn normalized(point: TouchPoint) -> (f64, f64) {
    (f64::from(point.x) / 65535.0, f64::from(point.y) / 65535.0)
}

/// One orientation request to the device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum OrientationAsk {
    Read,
    /// 90 degrees from where the device is.
    Turn(RotationDirection),
    /// To a held orientation, whatever the device has now.
    Set(Orientation),
}

/// How many times one orientation request may be sent: a read and a set are idempotent (one retry after a cut
/// link), a turn is not (repeating a written turn could rotate the device by 180 degrees).
fn orientation_attempts(ask: &OrientationAsk) -> usize {
    match ask {
        OrientationAsk::Turn(_) => 1,
        OrientationAsk::Read | OrientationAsk::Set(_) => 2,
    }
}

/// The orientation request of a wire value, or `None` for an unknown one.
pub(crate) fn orientation_request(raw: i32) -> Option<OrientationAsk> {
    match raw {
        ORIENTATION_READ => Some(OrientationAsk::Read),
        ORIENTATION_TURN_LEFT => Some(OrientationAsk::Turn(RotationDirection::Left)),
        ORIENTATION_TURN_RIGHT => Some(OrientationAsk::Turn(RotationDirection::Right)),
        ORIENTATION_SET_PORTRAIT => Some(OrientationAsk::Set(Orientation::Portrait)),
        ORIENTATION_SET_PORTRAIT_UPSIDE_DOWN => Some(OrientationAsk::Set(Orientation::PortraitUpsideDown)),
        ORIENTATION_SET_LANDSCAPE_LEFT => Some(OrientationAsk::Set(Orientation::LandscapeLeft)),
        ORIENTATION_SET_LANDSCAPE_RIGHT => Some(OrientationAsk::Set(Orientation::LandscapeRight)),
        _ => None,
    }
}

/// How a failed send is told to the daemon. `rejected`: the device never saw the report (a local state error,
/// e.g. a move without a finger down), so nothing was sent. `unavailable`: the link is gone.
pub(crate) fn classify_hid_error(error: &HidError) -> Failure {
    match error {
        HidError::Input(input) => ("rejected", input.to_string()),
        HidError::Device(device) => ("unavailable", format!("touch send failed: {device}")),
    }
}

/// Validates the raw usages of a key chord locally before touching the HID actor: 1..=6 keys, each a real key
/// (usage 0x04 or above; 0x00..0x03 are the reserved/error-roll-over codes), each one the virtual keyboard's
/// report can encode, and no key twice.
pub(crate) fn chord_usages(raw: &[u16]) -> Result<Vec<KeyboardUsage>, Failure> {
    if raw.is_empty() || raw.len() > MAX_CHORD_KEYS {
        return Err(("rejected", format!("key chord requires 1..={MAX_CHORD_KEYS} keys (got {})", raw.len())));
    }
    let mut usages = Vec::with_capacity(raw.len());
    for &usage in raw {
        if usage < 0x04 {
            return Err(("rejected", format!("key usage {usage:#x} is not a key (the lowest is 0x04)")));
        }
        let parsed = KeyboardUsage::new(usage).map_err(|error| ("rejected", error.to_string()))?;
        if usages.contains(&parsed) {
            return Err(("rejected", format!("duplicate key usage {usage:#x} in the chord")));
        }
        usages.push(parsed);
    }
    Ok(usages)
}

/// The reports of a chord, each the complete set of keys down: cumulative presses in order, then releases in
/// reverse order, ending with the empty set (2n reports). Modifiers pressed first are released last.
pub(crate) fn chord_reports(usages: &[KeyboardUsage]) -> Vec<BTreeSet<KeyboardUsage>> {
    let mut reports = Vec::with_capacity(usages.len() * 2);
    let mut down = BTreeSet::new();
    for usage in usages {
        down.insert(*usage);
        reports.push(down.clone());
    }
    for usage in usages.iter().rev() {
        down.remove(usage);
        reports.push(down.clone());
    }
    reports
}

/// How a failed chord is told to the daemon. Once a report was written, VoiceOver may have acted on the chord (or
/// seen keys held), so whatever the cause the outcome is unknown (`timeout`), never a plain `unavailable`.
pub(crate) fn chord_failure(failure: Failure, written: usize, total: usize) -> Failure {
    if written > 0 {
        ("timeout", format!("key chord cut after {written} of {total} reports; VoiceOver may have acted"))
    } else {
        failure
    }
}

/// Highest contact id the guest delivers (see `validate_multitouch_contacts`).
const MULTITOUCH_MAX_CONTACT_ID: u8 = 30;

/// Validates a multi-touch frame locally before touching the HID actor: 1..=5 contacts, ids in 0..=30,
/// and no duplicate ids within the same frame. `0xC0 | id` leaves six bits, but the guest's `dtuhidd`
/// dropped frames whose ids reach 0x20 (MT0 on the Xcode 27 simulator: 0...30 delivered, 31 and 32
/// dropped), so ids stay below it.
pub(crate) fn validate_multitouch_contacts(contacts: &[MultiTouchContact]) -> Result<(), Failure> {
    if contacts.is_empty() || contacts.len() > 5 {
        return Err(("rejected", format!("multitouch frame requires 1..=5 contacts (got {})", contacts.len())));
    }
    let mut seen = [false; 64];
    for contact in contacts {
        if contact.id > MULTITOUCH_MAX_CONTACT_ID {
            return Err((
                "rejected",
                format!("multitouch contact id {} exceeds {MULTITOUCH_MAX_CONTACT_ID}", contact.id),
            ));
        }
        let slot = usize::from(contact.id);
        if seen[slot] {
            return Err(("rejected", format!("duplicate multitouch contact id {}", contact.id)));
        }
        seen[slot] = true;
    }
    Ok(())
}

/// Monotonic nanosecond timestamp for multi-touch `0x09` reports (masked to 48 bits by `build_multitouch_report`).
fn mt_timestamp_nanos() -> u64 {
    const MASK: u64 = (1u64 << 48) - 1;
    static ORIGIN: OnceLock<Instant> = OnceLock::new();
    static LAST: AtomicU64 = AtomicU64::new(0);

    let candidate = ((ORIGIN.get_or_init(Instant::now).elapsed().as_nanos() as u64).saturating_add(1_000_000)) & MASK;
    let mut previous = LAST.load(Ordering::Relaxed);
    loop {
        let next = if candidate > previous {
            candidate
        } else if previous < MASK {
            previous + 1
        } else {
            candidate
        };
        match LAST.compare_exchange_weak(previous, next, Ordering::Relaxed, Ordering::Relaxed) {
            Ok(_) => return next,
            Err(actual) => previous = actual,
        }
    }
}

/// Encodes 1..=5 contacts as a 58-byte `0x09` variant A HID report for `mainTouchscreen`.
pub(crate) fn build_multitouch_report(contacts: &[MultiTouchContact], timestamp_nanos: u64) -> Vec<u8> {
    let mut r = vec![0u8; 58];
    r[0] = 0x09;
    r[1] = contacts.len() as u8;
    r[2] = 0x05;
    for (i, c) in contacts.iter().take(5).enumerate() {
        let o = 3 + 5 * i;
        r[o] = if c.touching { 0xC0 | c.id } else { c.id };
        r[o + 1..o + 3].copy_from_slice(&c.x.to_le_bytes());
        r[o + 3..o + 5].copy_from_slice(&c.y.to_le_bytes());
    }
    r[40] = 0x02;
    let ts48 = timestamp_nanos & ((1u64 << 48) - 1);
    r[44..50].copy_from_slice(&ts48.to_le_bytes()[..6]);
    r
}

enum TouchscreenSend<'a> {
    Single(TouchEvent),
    Multi(&'a [u8]),
}

/// The virtual keyboard of a generation: its own Universal Control connection, apart from the touch `client`
/// (a touch timeout then does not cost a new attach wait, and dropping this link is the hard reset for keys
/// stuck down) and the keyboard surface registered on it.
struct KeyboardLink {
    client: Client,
    service: u64,
}

struct HidHost {
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    client: Option<Client>,
    keyboard: Option<KeyboardLink>,
    indigo: Option<Indigo>,
    control: Option<DeviceControl>,
}

impl HidHost {
    async fn connect(&mut self) -> Result<Client, Failure> {
        Client::connect_rsd(&mut self.adapter, &mut self.rsd)
            .await
            .map_err(|error| ("unavailable", format!("universal HID service: {error}")))
    }

    async fn connect_indigo(&mut self) -> Result<Indigo, Failure> {
        Indigo::connect_rsd(&mut self.adapter, &mut self.rsd)
            .await
            .map_err(|error| ("unavailable", format!("indigo HID service: {error}")))
    }

    async fn connect_control(&mut self) -> Result<DeviceControl, Failure> {
        DeviceControl::connect_rsd(&mut self.adapter, &mut self.rsd)
            .await
            .map_err(|error| ("unavailable", format!("device control service: {error}")))
    }

    /// One Indigo edge (button or key), connecting first when no link is up and reconnecting once when the
    /// send finds the link cut (a failed one-way write committed nothing, so the resend is not a duplicate).
    async fn send_indigo(&mut self, action: &HidAction) -> Result<Instant, Failure> {
        for attempt in 0..2 {
            let mut indigo = match self.indigo.take() {
                Some(indigo) => indigo,
                None => self.connect_indigo().await?,
            };
            let started = Instant::now();
            let sent = match *action {
                HidAction::Button { page, usage, state } => {
                    indigo.send_button(u64::from(page), u64::from(usage), state).await
                }
                HidAction::Key { usage, state } => indigo.send_keyboard(u64::from(usage), state).await,
                HidAction::Edge { phase, point, edge } => {
                    indigo.send_digitizer(normalized(point), phase, edge, DigitizerTarget::MainScreen).await
                }
                _ => return Err(("rejected", "not an Indigo action".to_string())),
            };
            match sent {
                Ok(()) => {
                    self.indigo = Some(indigo);
                    return Ok(started);
                }
                Err(error @ HidError::Input(_)) => {
                    self.indigo = Some(indigo);
                    return Err(classify_hid_error(&error));
                }
                Err(error) if attempt == 1 => return Err(classify_hid_error(&error)),
                Err(_) => {}
            }
        }
        Err(("unavailable", "input send failed".to_string()))
    }

    /// The virtual keyboard link, created on first use: connect, register the keyboard surface, then wait for the
    /// device to attach it. Reused by the chords that follow within `KEYBOARD_IDLE`; dropping it detaches it.
    async fn keyboard_link(&mut self) -> Result<&mut KeyboardLink, Failure> {
        if self.keyboard.is_none() {
            let mut client = self.connect().await?;
            let service = client
                .create_keyboard_service(&KeyboardServiceConfiguration::default())
                .await
                .map_err(|error| ("unavailable", format!("virtual keyboard service: {error}")))?;
            tokio::time::sleep(KEYBOARD_ATTACH_WAIT).await;
            self.keyboard = Some(KeyboardLink { client, service });
        }
        self.keyboard.as_mut().ok_or(("unavailable", "virtual keyboard link missing".to_string()))
    }

    /// Writes a chord's reports in order, `written` counting the ones that went out (the caller needs it when the
    /// future is cut by a timeout). A link error before any write drops the link and retries once on a fresh one;
    /// after a write nothing is ever resent (the keys may already be down, and a repeat is a second command).
    async fn send_chord(&mut self, usages: &[KeyboardUsage], written: &mut usize) -> Result<(), Failure> {
        let reports = chord_reports(usages);
        let mut retried = false;
        while *written < reports.len() {
            let link = self.keyboard_link().await?;
            let report = reports[*written].clone();
            match link.client.set_keyboard_usages(link.service, report, None).await {
                Ok(()) => {
                    *written += 1;
                    if *written < reports.len() {
                        tokio::time::sleep(KEY_CHORD_STEP).await;
                    }
                }
                // Local state error: the link is fine.
                Err(error @ HidError::Input(_)) => return Err(classify_hid_error(&error)),
                Err(error) => {
                    self.keyboard = None;
                    if *written == 0 && !retried {
                        retried = true;
                        continue;
                    }
                    return Err(classify_hid_error(&error));
                }
            }
        }
        Ok(())
    }

    /// Releases every key of a cut chord on the live keyboard link, bounded; a release that fails or times out
    /// drops the link (the hard reset). Logged either way: a modifier left down would change later input.
    async fn release_keys(&mut self, events: &EventSink) {
        let Some(link) = self.keyboard.as_mut() else {
            events.issue("key chord cut; no keyboard link to release the keys on".to_string());
            return;
        };
        match tokio::time::timeout(KEY_RELEASE_TIMEOUT, link.client.cancel_keyboard(link.service, None)).await {
            Ok(Ok(())) => events.issue("key chord cut; every key released".to_string()),
            Ok(Err(error)) => {
                self.keyboard = None;
                events.issue(format!("key chord cut; releasing the keys failed, keyboard link dropped: {error}"));
            }
            Err(_) => {
                self.keyboard = None;
                events.issue("key chord cut; releasing the keys timed out, keyboard link dropped".to_string());
            }
        }
    }

    /// One orientation request. A read reconnects once when the link is cut. A turn is written at most once: a
    /// turn that failed after its write may have happened, and writing it again could turn the device by 180
    /// degrees, so the link is dropped (the next request reconnects) and the failure says the turn is unknown; the
    /// caller reads the orientation again.
    async fn orientation(&mut self, ask: OrientationAsk) -> Result<OrientationState, Failure> {
        let attempts = orientation_attempts(&ask);
        for attempt in 0..attempts {
            let mut control = match self.control.take() {
                Some(control) => control,
                None => self.connect_control().await?,
            };
            let answer = match &ask {
                OrientationAsk::Turn(direction) => control.rotate(*direction).await,
                OrientationAsk::Set(orientation) => control.set_orientation(orientation).await,
                OrientationAsk::Read => control.current_orientation().await,
            };
            match answer {
                Ok(state) => {
                    self.control = Some(control);
                    return Ok(state);
                }
                Err(error) if attempt + 1 == attempts => {
                    let message = if matches!(ask, OrientationAsk::Turn(_)) {
                        format!("the turn was not confirmed and not repeated; read the orientation again: {error}")
                    } else {
                        format!("device control request failed: {error}")
                    };
                    return Err(("unavailable", message));
                }
                Err(_) => {}
            }
        }
        Err(("unavailable", "device control request failed".to_string()))
    }

    async fn perform(&mut self, action: HidAction, events: &EventSink) -> Result<HidReply, Failure> {
        if action.detaches_keyboard() {
            self.keyboard = None;
        }
        match action {
            HidAction::Touch(event) => {
                self.touch_with_timeout(TouchscreenSend::Single(event), events).await.map(HidReply::Contact)
            }
            HidAction::MultiTouch(contacts) => {
                let report = build_multitouch_report(&contacts, mt_timestamp_nanos());
                self.touch_with_timeout(TouchscreenSend::Multi(&report), events).await.map(|_| HidReply::Sent)
            }
            HidAction::Orientation(ask) => {
                match tokio::time::timeout(ORIENTATION_TIMEOUT, self.orientation(ask)).await {
                    Ok(Ok(state)) => Ok(HidReply::Orientation(state)),
                    Ok(Err(failure)) => {
                        events.issue(format!("orientation request failed ({}): {}", failure.0, failure.1));
                        Err(failure)
                    }
                    Err(_) => {
                        self.control = None;
                        events.issue("orientation request timed out; the device control link was dropped".to_string());
                        Err(("timeout", "no orientation answer within 5 s".to_string()))
                    }
                }
            }
            HidAction::KeyChord(usages) => {
                let total = usages.len() * 2;
                let mut written = 0;
                let outcome = tokio::time::timeout(KEY_CHORD_TIMEOUT, self.send_chord(&usages, &mut written)).await;
                let (failure, timed_out) = match outcome {
                    Ok(Ok(())) => return Ok(HidReply::Sent),
                    Ok(Err(failure)) => (failure, false),
                    Err(_) => (("timeout", "no key chord acknowledgement within 5 s".to_string()), true),
                };
                if written > 0 {
                    self.release_keys(events).await;
                }
                if timed_out {
                    self.keyboard = None;
                }
                let failure = chord_failure(failure, written, total);
                events.issue(format!("key chord not completed ({}): {}", failure.0, failure.1));
                Err(failure)
            }
            indigo @ (HidAction::Button { .. } | HidAction::Key { .. } | HidAction::Edge { .. }) => {
                match tokio::time::timeout(TOUCH_TIMEOUT, self.send_indigo(&indigo)).await {
                    Ok(Ok(sent)) if matches!(indigo, HidAction::Edge { .. }) => Ok(HidReply::Contact(sent)),
                    Ok(Ok(_)) => Ok(HidReply::Sent),
                    Ok(Err(failure)) => {
                        events.issue(format!("input edge not sent ({}): {}", failure.0, failure.1));
                        Err(failure)
                    }
                    Err(_) => {
                        self.indigo = None;
                        events.issue("input edge timed out; the Indigo link was dropped".to_string());
                        Err(("timeout", "no input acknowledgement within 2 s".to_string()))
                    }
                }
            }
        }
    }

    /// Sends one touchscreen payload, connecting first when no link is up and reconnecting once when the send
    /// finds the link cut (the failed write committed nothing, so the resend is not a duplicate).
    async fn send_touchscreen(&mut self, send: TouchscreenSend<'_>) -> Result<Instant, Failure> {
        for attempt in 0..2 {
            let mut client = match self.client.take() {
                Some(client) => client,
                None => self.connect().await?,
            };
            // send_touch timestamps the report before its first write. Waiting for the
            // actor, connecting and any failed attempt all precede this instant.
            let started = Instant::now();
            let outcome = match send {
                TouchscreenSend::Single(event) => client.send_touch(event, None).await,
                TouchscreenSend::Multi(report) => {
                    client.send_report(DIGITIZER_SURFACE_MAIN_TOUCHSCREEN, report.to_vec()).await
                }
            };
            match outcome {
                Ok(()) => {
                    self.client = Some(client);
                    return Ok(started);
                }
                Err(error @ HidError::Input(_)) => {
                    // Local state error: the link is fine.
                    self.client = Some(client);
                    return Err(classify_hid_error(&error));
                }
                Err(error) if attempt == 1 => return Err(classify_hid_error(&error)),
                Err(_) => {} // the link is cut: dropped here, reconnected on the next attempt
            }
        }
        Err(("unavailable", "touch send failed".to_string()))
    }

    async fn touch_with_timeout(&mut self, send: TouchscreenSend<'_>, events: &EventSink) -> Result<Instant, Failure> {
        match tokio::time::timeout(TOUCH_TIMEOUT, self.send_touchscreen(send)).await {
            Ok(result) => {
                if let Err(failure) = &result {
                    events.issue(format!("touch not sent ({}): {}", failure.0, failure.1));
                }
                result
            }
            Err(_) => {
                // The future was dropped mid-write: the link and its contact state are unknown.
                self.client = None;
                events.issue("touch timed out; the HID link was dropped".to_string());
                Err(("timeout", "no touch acknowledgement within 2 s".to_string()))
            }
        }
    }
}

/// The HID actor: handles touches one at a time, in order. Ends when its channel closes.
pub(crate) async fn run_hid(
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    mut messages: mpsc::UnboundedReceiver<HidMsg>,
    events: EventSink,
    probe: TunnelProbe,
) {
    let mut host = HidHost { adapter, rsd, client: None, keyboard: None, indigo: None, control: None };
    let mut lost = false;
    let mut last_chord = tokio::time::Instant::now();
    loop {
        let message = tokio::select! {
            biased;
            message = messages.recv() => message,
            () = tokio::time::sleep_until(last_chord + KEYBOARD_IDLE), if host.keyboard.is_some() => {
                host.keyboard = None;
                continue;
            }
        };
        let Some(message) = message else { return };
        match message {
            HidMsg::TunnelLost => lost = true,
            HidMsg::Touch(command) => {
                let result = if lost {
                    Err(Probed::gone(("unavailable", "the tunnel to the device is closed".to_string())))
                } else {
                    let chord = matches!(command.action, HidAction::KeyChord(_));
                    let performed = host.perform(command.action, &events).await;
                    if chord {
                        last_chord = tokio::time::Instant::now();
                    }
                    match performed {
                        Ok(reply) => Ok(reply),
                        Err(failure) => Err(probed(&probe, &events, failure).await),
                    }
                };
                let _ = command.reply.send(result);
            }
        }
    }
}

/// Tells the serve loop a link was dropped and waits (bounded) for whether the tunnel survived; a failure
/// that left the link usable is not probed (same rule as the tools actor).
async fn probed(probe: &TunnelProbe, events: &EventSink, failure: Failure) -> Probed {
    if !drops_link(&failure) {
        return failure.into();
    }
    let tunnel = probe.check().await;
    events.issue(format!("{} ({}): tunnel {}", failure.1, failure.0, tunnel.as_str()));
    Probed { failure, tunnel: Some(tunnel) }
}

fn orientation_name(orientation: &Orientation) -> String {
    match orientation {
        Orientation::Portrait => "portrait".to_string(),
        Orientation::PortraitUpsideDown => "portraitUpsideDown".to_string(),
        Orientation::LandscapeLeft => "landscapeLeft".to_string(),
        Orientation::LandscapeRight => "landscapeRight".to_string(),
        Orientation::FaceUp => "faceUp".to_string(),
        Orientation::FaceDown => "faceDown".to_string(),
        Orientation::Unknown(other) => other.clone(),
    }
}

fn reply_json(result: &Result<HidReply, Probed>) -> String {
    reply_json_at(result, Instant::now())
}

fn reply_json_at(result: &Result<HidReply, Probed>, now: Instant) -> String {
    match result {
        Ok(HidReply::Orientation(state)) => format!(
            r#"{{"ok":true,"orientation":{},"nonFlatOrientation":{},"locked":{},"error":null}}"#,
            json_string(&orientation_name(&state.orientation)),
            json_string(&orientation_name(&state.non_flat_orientation)),
            state.locked
        ),
        Ok(HidReply::Contact(sent)) => format!(
            r#"{{"ok":true,"elapsedSinceSendNs":{},"error":null}}"#,
            now.saturating_duration_since(*sent).as_nanos()
        ),
        Ok(HidReply::Sent) => touch_json(&Ok(())),
        Err(probed) => touch_json(&Err(probed)),
    }
}

fn touch_json(result: &Result<(), &Probed>) -> String {
    match result {
        Ok(()) => r#"{"ok":true,"error":null}"#.to_string(),
        Err(probed) => format!(r#"{{"ok":false,"error":{}}}"#, probed_error_value(probed)),
    }
}

/// Sends one touch phase to the iPhone's main touchscreen and waits until the HID send completed (bounded to
/// 2 s). `phase`: 0 down, 1 move, 2 up, 3 cancel (releases at the last sent point; `x`/`y` ignored). `x` and
/// `y` are panel units 0..65535 in the portrait panel space. No media session is started. Writes a malloc'd
/// JSON answer to `out_json` (free it with `trail_idevice_string_free`):
/// `{"ok":true,"error":null}` or `{"ok":false,"error":{"kind":"unavailable|timeout|rejected|other","message":"..."}}`.
/// Single contacts and digitizer edges also return `elapsedSinceSendNs` on success, excluding queue and setup time.
/// `unavailable`: the tunnel or HID link is gone, nothing was delivered; `timeout`: the report may have been
/// written (outcome unknown); `rejected`: refused locally before any write (e.g. a move without a finger down,
/// or an unknown phase). `out_json` is left null for a null handle.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_touch_json(
    generation: *const TrailIDeviceGeneration,
    phase: i32,
    x: u16,
    y: u16,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let result = match touch_event(phase, x, y) {
        None => Err(Probed::from(("rejected", format!("unknown touch phase {phase}")))),
        Some(event) => perform(generation, HidAction::Touch(event)),
    };
    unsafe { write_json(out_json, reply_json(&result)) };
}

/// Sends one multi-touch HID frame (1..=5 contacts, report `0x09` variant A) to the iPhone's main
/// touchscreen and waits until the HID send completed (bounded to 2 s). No media session is started.
/// `id` must be 0..=30 and unique within the frame; `count` must be 1..=5. Answers like
/// `trail_idevice_generation_touch_json`.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`; `contacts` must be
/// null or point to `count` initialized `TrailIDeviceTouchContact` values; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_multitouch_json(
    generation: *const TrailIDeviceGeneration,
    contacts: *const TrailIDeviceTouchContact,
    count: usize,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let result = if contacts.is_null() {
        Err(Probed::from(("rejected", "multitouch contacts pointer is null".to_string())))
    } else if count == 0 || count > 5 {
        Err(Probed::from(("rejected", format!("multitouch frame requires 1..=5 contacts (got {count})"))))
    } else {
        let slice = unsafe { std::slice::from_raw_parts(contacts, count) };
        let parsed: Vec<MultiTouchContact> = slice
            .iter()
            .map(|c| MultiTouchContact { id: c.id, touching: c.touching, x: c.x, y: c.y })
            .collect();
        match validate_multitouch_contacts(&parsed) {
            Err(failure) => Err(Probed::from(failure)),
            Ok(()) => perform(generation, HidAction::MultiTouch(parsed)),
        }
    };
    unsafe { write_json(out_json, reply_json(&result)) };
}

fn perform(generation: &TrailIDeviceGeneration, action: HidAction) -> Result<HidReply, Probed> {
    let (reply, answer) = oneshot::channel();
    // A closed generation or an ended thread is a tunnel that is gone.
    submit(generation, Request::Hid(TouchCommand { action, reply })).map_err(Probed::gone)?;
    answer
        .blocking_recv()
        .map_err(|_| Probed::gone(("unavailable", "the generation thread ended".to_string())))?
}

unsafe fn write_json(out_json: *mut *mut c_char, json: String) {
    unsafe { *out_json = crate::c_string_into_raw(json) };
}

/// Sends one button edge through Indigo and waits until the send completed (bounded to 2 s). `page` and
/// `usage` are the HID usage page and usage (Consumer 0x0C: Home 0x40, Lock 0x30, volume up 0xE9, volume
/// down 0xEA). `state`: 0 down, 1 up, 2 cancel. Answers like `trail_idevice_generation_touch_json`.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_button_json(
    generation: *const TrailIDeviceGeneration,
    page: u16,
    usage: u16,
    state: i32,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let result = match button_state(state) {
        None => Err(Probed::from(("rejected", format!("unknown button state {state}")))),
        Some(state) => perform(generation, HidAction::Button { page, usage, state }),
    };
    unsafe { write_json(out_json, reply_json(&result)) };
}

/// Sends one keyboard key edge (HID keyboard page 0x07 `usage`, e.g. 0x04 'a', 0xE1 left shift) through
/// Indigo and waits until the send completed (bounded to 2 s). `state`: 0 down, 1 up, 2 cancel. Answers like
/// `trail_idevice_generation_touch_json`.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_key_json(
    generation: *const TrailIDeviceGeneration,
    usage: u16,
    state: i32,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let result = match button_state(state) {
        None => Err(Probed::from(("rejected", format!("unknown key state {state}")))),
        Some(state) => perform(generation, HidAction::Key { usage, state }),
    };
    unsafe { write_json(out_json, reply_json(&result)) };
}

/// Sends one key chord through the Universal Control virtual keyboard (the surface VoiceOver reads from the host,
/// which the Indigo keyboard of `trail_idevice_generation_key_json` is not) and waits until it completed. `usages`
/// points to `count` HID keyboard page 0x07 usages (0x04 or above, no duplicates), `count` 1..=6, modifiers
/// first: every key goes down in order (each report the full set held), then up in reverse, so
/// `[E0, E2, 4F]` is Control+Option+Right. Blocks up to 5 s (the first chord of a generation also attaches the
/// keyboard, 800 ms). Answers like `trail_idevice_generation_touch_json`; `timeout` means some report was written
/// and VoiceOver may have acted (a cut chord releases the keys best-effort).
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`; `usages` null or pointing to
/// `count` initialized `u16`; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_key_chord_json(
    generation: *const TrailIDeviceGeneration,
    usages: *const u16,
    count: usize,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let result = if usages.is_null() {
        Err(Probed::from(("rejected", "key chord usages pointer is null".to_string())))
    } else if count == 0 || count > MAX_CHORD_KEYS {
        Err(Probed::from(("rejected", format!("key chord requires 1..={MAX_CHORD_KEYS} keys (got {count})"))))
    } else {
        let raw = unsafe { std::slice::from_raw_parts(usages, count) };
        match chord_usages(raw) {
            Err(failure) => Err(Probed::from(failure)),
            Ok(parsed) => perform(generation, HidAction::KeyChord(parsed)),
        }
    };
    unsafe { write_json(out_json, reply_json(&result)) };
}

/// Sends one sample of a drag through Indigo's digitizer and waits until the send completed (bounded to 2 s).
/// `phase`: 0 start, 1 move, 2 end. `x`/`y`: panel units 0..65535 in the portrait panel space, like a touch.
/// `edge`: 0 none (a plain touch), 1 top, 2 left, 3 bottom, 4 right: with an edge the drag is a system edge
/// gesture (from the bottom: Home, or held, the App Switcher; from the top: Notification Center), which the
/// `mainTouchscreen` report cannot make. Answers like `trail_idevice_generation_touch_json`.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_edge_json(
    generation: *const TrailIDeviceGeneration,
    phase: i32,
    x: u16,
    y: u16,
    edge: i32,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let result = match (digitizer_phase(phase), digitizer_edge(edge)) {
        (None, _) => Err(Probed::from(("rejected", format!("unknown digitizer phase {phase}")))),
        (_, None) => Err(Probed::from(("rejected", format!("unknown edge {edge}")))),
        (Some(phase), Some(edge)) => {
            perform(generation, HidAction::Edge { phase, point: TouchPoint::new(x, y), edge })
        }
    };
    unsafe { write_json(out_json, reply_json(&result)) };
}

/// Reads the device orientation (`request` 0), turns the device 90 degrees counter-clockwise (1) or clockwise (2)
/// first, or sets it to portrait (3), portraitUpsideDown (4), landscapeLeft (5) or landscapeRight (6), bounded to 5 s. Writes
/// `{"ok":true,"orientation":"portrait|portraitUpsideDown|landscapeLeft|landscapeRight|faceUp|faceDown|<other>",
/// "nonFlatOrientation":"...","locked":false,"error":null}` or an error like `trail_idevice_generation_touch_json`.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_orientation_json(
    generation: *const TrailIDeviceGeneration,
    request: i32,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let result = match orientation_request(request) {
        None => Err(Probed::from(("rejected", format!("unknown orientation request {request}")))),
        Some(ask) => perform(generation, HidAction::Orientation(ask)),
    };
    unsafe { write_json(out_json, reply_json(&result)) };
}

#[cfg(test)]
mod tests {
    use super::*;
    use idevice::IdeviceError;
    use idevice::core_device::HidInputError;

    #[test]
    fn a_turn_is_never_sent_twice_but_a_read_is_retried() {
        assert_eq!(orientation_attempts(&OrientationAsk::Read), 2);
        // A set lands on the same orientation however many times it is written.
        assert_eq!(orientation_attempts(&OrientationAsk::Set(Orientation::Portrait)), 2);
        for direction in [RotationDirection::Left, RotationDirection::Right] {
            assert_eq!(orientation_attempts(&OrientationAsk::Turn(direction)), 1);
        }
    }

    #[test]
    fn a_finger_on_the_screen_detaches_the_virtual_keyboard_and_voice_overs_gestures_do_not() {
        let point = TouchPoint::new(1, 2);
        assert!(HidAction::Touch(TouchEvent::Down(point)).detaches_keyboard());
        assert!(!HidAction::Touch(TouchEvent::Up(point)).detaches_keyboard());
        let contact = MultiTouchContact { id: 1, touching: true, x: 1, y: 2 };
        assert!(!HidAction::MultiTouch(vec![contact]).detaches_keyboard());
        assert!(!HidAction::KeyChord(chord_usages(&[0x04]).unwrap()).detaches_keyboard());
    }

    #[test]
    fn edge_wire_values_map_to_digitizer_samples() {
        assert_eq!(digitizer_phase(0), Some(DigitizerEventType::Start));
        assert_eq!(digitizer_phase(1), Some(DigitizerEventType::Position));
        assert_eq!(digitizer_phase(2), Some(DigitizerEventType::End));
        assert_eq!(digitizer_phase(3), None);
        assert_eq!(digitizer_edge(0), Some(DigitizerEdge::None));
        assert_eq!(digitizer_edge(1), Some(DigitizerEdge::Top));
        assert_eq!(digitizer_edge(2), Some(DigitizerEdge::Left));
        assert_eq!(digitizer_edge(3), Some(DigitizerEdge::Bottom));
        assert_eq!(digitizer_edge(4), Some(DigitizerEdge::Right));
        assert_eq!(digitizer_edge(5), None);
        assert_eq!(normalized(TouchPoint::new(0, 65535)), (0.0, 1.0));
        assert_eq!(normalized(TouchPoint::new(32768, 0)).0, 32768.0 / 65535.0);
    }

    #[test]
    fn phases_map_to_touch_events() {
        let point = TouchPoint::new(10, 65535);
        assert_eq!(touch_event(TOUCH_PHASE_DOWN, 10, 65535), Some(TouchEvent::Down(point)));
        assert_eq!(touch_event(TOUCH_PHASE_MOVE, 10, 65535), Some(TouchEvent::Move(point)));
        assert_eq!(touch_event(TOUCH_PHASE_UP, 10, 65535), Some(TouchEvent::Up(point)));
        assert_eq!(touch_event(TOUCH_PHASE_CANCEL, 1, 2), Some(TouchEvent::Cancel));
        assert_eq!(touch_event(4, 0, 0), None);
        assert_eq!(touch_event(-1, 0, 0), None);
    }

    #[test]
    fn local_state_errors_are_rejected_and_link_errors_unavailable() {
        let state = HidError::Input(HidInputError::InvalidStateTransition("move without down"));
        assert_eq!(classify_hid_error(&state).0, "rejected");
        let link = HidError::Device(IdeviceError::NoEstablishedConnection);
        let failure = classify_hid_error(&link);
        assert_eq!(failure.0, "unavailable");
        assert!(failure.1.contains("touch send failed"));
    }

    #[test]
    fn button_states_and_orientation_requests_map() {
        assert_eq!(button_state(BUTTON_STATE_DOWN), Some(ButtonState::Down));
        assert_eq!(button_state(BUTTON_STATE_UP), Some(ButtonState::Up));
        assert_eq!(button_state(BUTTON_STATE_CANCEL), Some(ButtonState::Canceled));
        assert_eq!(button_state(3), None);
        assert_eq!(orientation_request(ORIENTATION_READ), Some(OrientationAsk::Read));
        assert_eq!(orientation_request(ORIENTATION_TURN_LEFT), Some(OrientationAsk::Turn(RotationDirection::Left)));
        assert_eq!(orientation_request(ORIENTATION_TURN_RIGHT), Some(OrientationAsk::Turn(RotationDirection::Right)));
        assert_eq!(orientation_request(ORIENTATION_SET_PORTRAIT), Some(OrientationAsk::Set(Orientation::Portrait)));
        assert_eq!(orientation_request(ORIENTATION_SET_LANDSCAPE_RIGHT), Some(OrientationAsk::Set(Orientation::LandscapeRight)));
        assert_eq!(orientation_request(7), None);
    }

    #[test]
    fn orientation_json_shape() {
        let state = OrientationState {
            orientation: Orientation::FaceUp,
            non_flat_orientation: Orientation::LandscapeLeft,
            locked: true,
        };
        assert_eq!(
            reply_json(&Ok(HidReply::Orientation(state))),
            r#"{"ok":true,"orientation":"faceUp","nonFlatOrientation":"landscapeLeft","locked":true,"error":null}"#
        );
        assert_eq!(reply_json(&Ok(HidReply::Sent)), r#"{"ok":true,"error":null}"#);
    }

    #[test]
    fn a_contact_ack_measures_from_the_send_to_the_reply() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/138
        let sent = Instant::now();
        let reply = Ok(HidReply::Contact(sent));
        assert_eq!(
            reply_json_at(&reply, sent + Duration::from_millis(80)),
            r#"{"ok":true,"elapsedSinceSendNs":80000000,"error":null}"#
        );
    }

    #[test]
    fn touch_json_shapes() {
        assert_eq!(touch_json(&Ok(())), r#"{"ok":true,"error":null}"#);
        let json = touch_json(&Err(&Probed::from(("timeout", "no \"ack\"".to_string()))));
        assert_eq!(json, r#"{"ok":false,"error":{"kind":"timeout","message":"no \"ack\""}}"#);
        // A probed failure carries the tunnel verdict.
        let lost = Probed::gone(("unavailable", "the tunnel to the device is closed".to_string()));
        assert_eq!(
            touch_json(&Err(&lost)),
            r#"{"ok":false,"error":{"kind":"unavailable","message":"the tunnel to the device is closed","tunnel":"lost"}}"#
        );
        let alive = Probed { failure: ("timeout", "slow".to_string()), tunnel: Some(crate::generation::Tunnel::Alive) };
        assert!(touch_json(&Err(&alive)).contains(r#""tunnel":"alive""#));
    }

    #[test]
    fn multitouch_report_encodes_one_two_and_five_contacts() {
        let ts = 0x0102_0304_0506_0708u64;
        let expected_ts = [0x08, 0x07, 0x06, 0x05, 0x04, 0x03];

        // 1 contact touching
        let one = build_multitouch_report(
            &[MultiTouchContact { id: 2, touching: true, x: 0x1234, y: 0xABCD }],
            ts,
        );
        assert_eq!(one.len(), 58);
        assert_eq!(&one[0..3], &[0x09, 0x01, 0x05]);
        assert_eq!(&one[3..8], &[0xC2, 0x34, 0x12, 0xCD, 0xAB]);
        assert_eq!(&one[8..40], &[0u8; 32]);
        assert_eq!(one[40], 0x02);
        assert_eq!(&one[41..44], &[0u8; 3]);
        assert_eq!(&one[44..50], &expected_ts);
        assert_eq!(&one[50..58], &[0u8; 8]);

        // 2 contacts: one touching, one releasing
        let two = build_multitouch_report(
            &[
                MultiTouchContact { id: 2, touching: true, x: 100, y: 200 },
                MultiTouchContact { id: 3, touching: false, x: 65535, y: 0 },
            ],
            ts,
        );
        assert_eq!(two.len(), 58);
        assert_eq!(&two[0..3], &[0x09, 0x02, 0x05]);
        assert_eq!(&two[3..8], &[0xC2, 100, 0, 200, 0]);
        assert_eq!(&two[8..13], &[0x03, 0xFF, 0xFF, 0x00, 0x00]);
        assert_eq!(&two[13..40], &[0u8; 27]);
        assert_eq!(two[40], 0x02);
        assert_eq!(&two[44..50], &expected_ts);

        // 5 contacts (maximum), testing the id upper bound (30)
        let five = build_multitouch_report(
            &[
                MultiTouchContact { id: 0, touching: true, x: 1, y: 2 },
                MultiTouchContact { id: 1, touching: false, x: 3, y: 4 },
                MultiTouchContact { id: 2, touching: true, x: 5, y: 6 },
                MultiTouchContact { id: 10, touching: false, x: 7, y: 8 },
                MultiTouchContact { id: 30, touching: true, x: 9, y: 10 },
            ],
            ts,
        );
        assert_eq!(five.len(), 58);
        assert_eq!(&five[0..3], &[0x09, 0x05, 0x05]);
        assert_eq!(five[3], 0xC0);
        assert_eq!(five[8], 0x01);
        assert_eq!(five[13], 0xC2);
        assert_eq!(five[18], 10);
        assert_eq!(five[23], 0xC0 | 30);
        assert_eq!(&five[24..28], &[9, 0, 10, 0]);
        assert_eq!(&five[28..40], &[0u8; 12]);
        assert_eq!(five[40], 0x02);
        assert_eq!(&five[44..50], &expected_ts);
    }

    #[test]
    fn multitouch_validation_rejects_invalid_frames_locally() {
        let contact = |id| MultiTouchContact { id, touching: true, x: 0, y: 0 };

        assert_eq!(validate_multitouch_contacts(&[]).unwrap_err().0, "rejected");
        assert_eq!(
            validate_multitouch_contacts(&[contact(0), contact(1), contact(2), contact(3), contact(4), contact(5)])
                .unwrap_err()
                .0,
            "rejected"
        );
        assert_eq!(validate_multitouch_contacts(&[contact(31)]).unwrap_err().0, "rejected");
        assert_eq!(validate_multitouch_contacts(&[contact(2), contact(2)]).unwrap_err().0, "rejected");

        assert!(validate_multitouch_contacts(&[contact(0)]).is_ok());
        assert!(validate_multitouch_contacts(&[contact(0), contact(1), contact(2), contact(3), contact(30)]).is_ok());
    }

    #[test]
    fn key_chord_validation_rejects_locally() {
        assert_eq!(chord_usages(&[]).unwrap_err().0, "rejected");
        assert_eq!(chord_usages(&[0xE0, 0xE2, 0x4F, 0x04, 0x05, 0x06, 0x07]).unwrap_err().0, "rejected");
        assert_eq!(chord_usages(&[0x03]).unwrap_err().0, "rejected");
        assert_eq!(chord_usages(&[0xE0, 0x00]).unwrap_err().0, "rejected");
        // Beyond what the virtual keyboard's report encodes.
        assert_eq!(chord_usages(&[0xF0]).unwrap_err().0, "rejected");
        assert_eq!(chord_usages(&[0x1_00]).unwrap_err().0, "rejected");
        assert_eq!(chord_usages(&[0xE0, 0x4F, 0xE0]).unwrap_err().0, "rejected");

        let ok = chord_usages(&[0xE0, 0xE2, 0x4F]).unwrap();
        assert_eq!(ok.iter().map(|u| u.raw()).collect::<Vec<_>>(), vec![0xE0, 0xE2, 0x4F]);
        assert!(chord_usages(&[0x29]).is_ok());
        assert!(chord_usages(&[0xE0, 0xE1, 0xE2, 0xE3, 0x04, 0x05]).is_ok());
    }

    #[test]
    fn key_chord_reports_press_in_order_and_release_in_reverse() {
        let usages = chord_usages(&[0xE0, 0xE2, 0x4F]).unwrap();
        let reports = chord_reports(&usages);
        let raw = |set: &BTreeSet<KeyboardUsage>| set.iter().map(|u| u.raw()).collect::<Vec<_>>();
        assert_eq!(reports.len(), 6);
        assert_eq!(raw(&reports[0]), vec![0xE0]);
        assert_eq!(raw(&reports[1]), vec![0xE0, 0xE2]);
        assert_eq!(raw(&reports[2]), vec![0x4F, 0xE0, 0xE2]);
        // Released in reverse: the key first, the first modifier last, then nothing down.
        assert_eq!(raw(&reports[3]), vec![0xE0, 0xE2]);
        assert_eq!(raw(&reports[4]), vec![0xE0]);
        assert!(reports[5].is_empty());

        let single = chord_reports(&chord_usages(&[0x29]).unwrap());
        assert_eq!(single.len(), 2);
        assert_eq!(raw(&single[0]), vec![0x29]);
        assert!(single[1].is_empty());
    }

    #[test]
    fn key_chord_cut_after_a_write_is_outcome_unknown() {
        let link = ("unavailable", "universal HID service: gone".to_string());
        // Nothing written: the failure is the cause, untouched (a retry or a plain error is safe).
        assert_eq!(chord_failure(link.clone(), 0, 6), link);
        // A report went out: the outcome is unknown whatever the cause.
        let cut = chord_failure(link, 2, 6);
        assert_eq!(cut.0, "timeout");
        assert!(cut.1.contains("2 of 6 reports") && cut.1.contains("VoiceOver may have acted"));
        let rejected = chord_failure(("rejected", "x".to_string()), 1, 2);
        assert_eq!(rejected.0, "timeout");
    }

    #[test]
    fn multitouch_timestamps_are_monotonic() {
        let first = mt_timestamp_nanos();
        let second = mt_timestamp_nanos();
        assert!(first >= 1_000_000);
        assert!(second > first || (first == (1u64 << 48) - 1 && second < first));
    }
}
