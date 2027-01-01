//! Pairing a new iPhone or iPad, three ways.
//!
//! - **QR**: the Mac opens a short window and shows a QR with a one-time secret of kind `qr`; the
//!   device sends the secret and a signing request made with its Secure Enclave key. Opening the
//!   QR is the person's act of presence, so the request is allowed at once (the service does it)
//!   and the Mac only tells the person afterwards.
//! - **Link**: the same, with a secret of kind `link` (the person clicked "Copy Link"). The request
//!   waits until the person at the Mac allows or refuses it; both screens show the same six-digit
//!   code, so the person allows the device they hold.
//! - **Nearby**: the Mac commits to a nonce before it sees the device's, then shows the six digits
//!   from both nonces and keys (`TrailRemotePairingSAS`). Once the person enters them on the device,
//!   the device can check the Mac's nonce and the person at the Mac can allow the request.
//!   Only one request at a time, only while an approver is present, limited per source address
//!   (an IPv6 /64 counts as one address). Three consecutive refusals, exhausted codes or shown
//!   requests left to expire pause nearby pairing. An unseen expiry never counts against the Mac.

use std::collections::{HashMap, HashSet};
use std::net::Ipv6Addr;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime};

use futures_util::future::BoxFuture;
use sha2::{Digest, Sha256};
use trail_base::{
    ChangeSignal, ContinuousRuntimeClock, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult,
    monotonic_deadline,
};
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;
use zeroize::Zeroize;

use crate::random::{lowercase_hex, random_hex};
use crate::remote_access::remote_client_store::RemoteClientStore;
use crate::support::dates::{self, WallClock, system_wall_clock};
use crate::support::signing_request::{SigningRequest, p256_subject_public_key_info};
use crate::trail_remote_pairing::trail_remote_pairing_sas::TrailRemotePairingSAS;

/// Which secret a window issues.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RemotePairingSecretKind {
    Qr,
    Link,
}

impl RemotePairingSecretKind {
    pub const ALL: [Self; 2] = [Self::Qr, Self::Link];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Qr => "qr",
            Self::Link => "link",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.as_str() == raw)
    }
}

/// How a request came in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RemotePairingKind {
    Qr,
    Link,
    Nearby,
}

impl RemotePairingKind {
    pub const ALL: [Self; 3] = [Self::Qr, Self::Link, Self::Nearby];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Qr => "qr",
            Self::Link => "link",
            Self::Nearby => "nearby",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.as_str() == raw)
    }
}

/// A pairing window: its one-time secret and until when it takes one.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RemotePairingSession {
    pub session_id: String,
    pub secret: String,
    pub kind: RemotePairingSecretKind,
    pub expires_at: SystemTime,
    pub failed_attempts: usize,
    pub used: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RemotePairingState {
    /// A nearby request that waits for the device's nonce.
    AwaitingReveal,
    Pending,
    Allowed,
    Refused,
    Expired,
}

impl RemotePairingState {
    pub const ALL: [Self; 5] = [Self::AwaitingReveal, Self::Pending, Self::Allowed, Self::Refused, Self::Expired];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::AwaitingReveal => "awaitingReveal",
            Self::Pending => "pending",
            Self::Allowed => "allowed",
            Self::Refused => "refused",
            Self::Expired => "expired",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|state| state.as_str() == raw)
    }

    fn is_waiting(self) -> bool {
        matches!(self, Self::Pending | Self::AwaitingReveal)
    }
}

/// A device's request to pair.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct RemotePairingRequest {
    pub request_id: String,
    pub kind: RemotePairingKind,
    /// Source address of the device's request; `None` when the transport did not give one.
    pub origin: Option<String>,
    pub device_name: String,
    pub device_model: String,
    pub signing_request_der: Vec<u8>,
    pub key_fingerprint: String,
    /// For nearby pairing, only the Mac's approval window may display this value.
    pub confirmation_code: String,
    pub code_verified: bool,
    pub attempts_exhausted: bool,
    failed_attempts: usize,
    /// Independent of the wall clock so a clock adjustment cannot extend a nearby request.
    nearby_deadline: Option<u64>,
    pub requested_at: SystemTime,
    pub state: RemotePairingState,
    /// When the request entered its current state.
    pub state_since: SystemTime,
    pub client_id: Option<String>,
    pub certificate_der: Option<Vec<u8>>,
    /// When an approver put the request in front of the person at the Mac.
    pub shown_at: Option<SystemTime>,
    /// SHA-256 of the device key's SubjectPublicKeyInfo (nearby).
    pub key_hash: Vec<u8>,
    /// Secret until the code is verified. Only the requesting device needs the opening.
    mac_nonce: Vec<u8>,
    pub commitment: Vec<u8>,
    pub device_nonce: Vec<u8>,
}

impl std::fmt::Debug for RemotePairingRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RemotePairingRequest")
            .field("kind", &self.kind)
            .field("state", &self.state)
            .field("code_verified", &self.code_verified)
            .finish_non_exhaustive()
    }
}

impl RemotePairingRequest {
    pub fn verified_mac_nonce(&self) -> Option<&[u8]> {
        (self.kind == RemotePairingKind::Nearby
            && self.code_verified
            && matches!(self.state, RemotePairingState::Pending | RemotePairingState::Allowed))
        .then_some(self.mac_nonce.as_slice())
    }

    fn end(&mut self, state: RemotePairingState, now: SystemTime) {
        self.state = state;
        self.state_since = now;
        if self.kind == RemotePairingKind::Nearby {
            self.confirmation_code.zeroize();
            if state != RemotePairingState::Allowed {
                self.mac_nonce.zeroize();
            }
            self.device_nonce.zeroize();
        }
    }

    /// What the device reads: a QR request has no prompt to wait for.
    pub fn is_shown(&self) -> bool {
        self.kind == RemotePairingKind::Qr || self.shown_at.is_some()
    }
}

/// What the Desktop reads about nearby pairing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RemoteNearbyPairingState {
    pub accepting: bool,
    pub approver_present: bool,
    pub paused_until: Option<SystemTime>,
}

/// Hears whether nearby pairing is accepted, whenever that changes.
pub type RemotePairingAvailabilityObserver = Arc<dyn Fn(bool) -> BoxFuture<'static, ()> + Send + Sync>;

#[derive(Default)]
struct CoordinatorState {
    sessions: HashMap<RemotePairingSecretKind, RemotePairingSession>,
    requests: HashMap<String, RemotePairingRequest>,
    recent_attempts: Vec<SystemTime>,
    /// Nearby attempts have their own minute budget: spam on that route never closes the QR's.
    recent_nearby_attempts: Vec<SystemTime>,
    nearby_request_times: HashMap<String, Vec<SystemTime>>,
    consecutive_nearby_failures: usize,
    nearby_paused_until: Option<SystemTime>,
    approver_seen_at: Option<SystemTime>,
    availability_observer: Option<RemotePairingAvailabilityObserver>,
    last_announced_availability: Option<RemoteNearbyPairingState>,
    availability_timers: HashMap<Uuid, OwnedTask<()>>,
    /// Requests being allowed right now (certificate issued, client saved): no second decision
    /// may start on them until `decide` finishes or `abandon_decision` gives them back.
    deciding: HashSet<String>,
}

/// The pairing windows and requests of this daemon.
pub struct RemotePairingCoordinator {
    state: Mutex<CoordinatorState>,
    pub(super) signal: ChangeSignal<()>,
    clock: SharedClock,
    wall_clock: WallClock,
    this: Weak<RemotePairingCoordinator>,
}

impl RemotePairingCoordinator {
    pub const SESSION_LIFETIME: f64 = 120.0;
    /// A nearby request waits this long for the device's nonce.
    pub const NEARBY_REVEAL_LIFETIME: f64 = 30.0;
    /// A revealed nearby request waits this long for the person at the Mac.
    pub const NEARBY_APPROVAL_LIFETIME: f64 = 120.0;
    /// A third wrong entry ends this request and counts as a refusal.
    pub const MAXIMUM_CODE_ATTEMPTS: usize = 3;
    /// Nearby requests accepted per source address in `NEARBY_ADDRESS_WINDOW`.
    pub const MAXIMUM_NEARBY_REQUESTS_PER_ADDRESS: usize = 3;
    pub const NEARBY_ADDRESS_WINDOW: f64 = 600.0;
    /// This many nearby requests the person refused, or saw and let expire, in a row pause nearby
    /// pairing. Requests that expire unshown (never revealed, or no approver put the prompt up)
    /// never count.
    pub const NEARBY_FAILURES_BEFORE_PAUSE: usize = 3;
    pub const NEARBY_PAUSE_DURATION: f64 = 600.0;
    /// An approver (the Desktop reading the status) counts as present this long after its last
    /// read.
    pub const APPROVER_PRESENCE_WINDOW: f64 = 10.0;
    /// Finished requests stay readable this long after they were made.
    pub const RETENTION: f64 = 600.0;
    /// A wrong secret this many times closes the window.
    pub const MAXIMUM_FAILED_ATTEMPTS: usize = 5;
    /// Pairing attempts accepted per minute, whatever the session: a guessing device gets nowhere.
    pub const MAXIMUM_ATTEMPTS_PER_MINUTE: usize = 10;
    /// An unanswered request expires after this long.
    pub const REQUEST_LIFETIME: f64 = 300.0;

    /// A coordinator on the system's clocks.
    pub fn new() -> Arc<Self> {
        Self::with_clocks(ContinuousRuntimeClock::shared(), system_wall_clock())
    }

    /// A coordinator whose timers sleep on `clock` and read the date from `wall_clock`.
    pub fn with_clocks(clock: SharedClock, wall_clock: WallClock) -> Arc<Self> {
        Arc::new_cyclic(|this| Self {
            state: Mutex::new(CoordinatorState::default()),
            signal: ChangeSignal::new(),
            clock,
            wall_clock,
            this: this.clone(),
        })
    }

    fn state(&self) -> MutexGuard<'_, CoordinatorState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Opens a new window of `kind`, closing the previous one of that kind. The kinds are
    /// independent: copying the link does not close the QR.
    pub fn start_session(&self, kind: RemotePairingSecretKind, now: SystemTime) -> TrailResult<RemotePairingSession> {
        let session = RemotePairingSession {
            session_id: format!("pair-{}", random_hex(8)?),
            secret: random_hex(16)?,
            kind,
            expires_at: dates::adding(now, Self::SESSION_LIFETIME),
            failed_attempts: 0,
            used: false,
        };
        self.state().sessions.insert(kind, session.clone());
        Ok(session)
    }

    pub fn active_session(&self, kind: RemotePairingSecretKind, now: SystemTime) -> Option<RemotePairingSession> {
        let state = self.state();
        let session = state.sessions.get(&kind)?;
        if session.used || session.expires_at <= now || session.failed_attempts >= Self::MAXIMUM_FAILED_ATTEMPTS {
            return None;
        }
        Some(session.clone())
    }

    /// Requests waiting for the person at the Mac: nearby ones once revealed, and links. A QR
    /// request never waits (it is allowed as it comes in).
    pub fn pending_requests(&self, now: SystemTime) -> Vec<RemotePairingRequest> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let mut pending: Vec<RemotePairingRequest> = state
            .requests
            .values()
            .filter(|request| request.state == RemotePairingState::Pending && request.kind != RemotePairingKind::Qr)
            .cloned()
            .collect();
        sort_by_request_date(&mut pending);
        pending
    }

    /// Devices that paired by QR in the last ten minutes, for the Mac's "paired" notice.
    pub fn recent_direct_pairings(&self, now: SystemTime) -> Vec<RemotePairingRequest> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let mut direct: Vec<RemotePairingRequest> = state
            .requests
            .values()
            .filter(|request| {
                request.kind == RemotePairingKind::Qr
                    && request.state == RemotePairingState::Allowed
                    && dates::interval(now, request.state_since) < Self::RETENTION
            })
            .cloned()
            .collect();
        sort_by_request_date(&mut direct);
        direct
    }

    /// An approver (the Desktop) read the status now.
    pub async fn mark_approver_present(&self, now: SystemTime) {
        {
            let mut state = self.state();
            state.approver_seen_at = Some(now);
            self.schedule_availability_check(&mut state, Self::APPROVER_PRESENCE_WINDOW);
        }
        self.refresh_availability(now).await;
    }

    pub fn approver_present(&self, now: SystemTime) -> bool {
        Self::approver_present_in(&self.state(), now)
    }

    fn approver_present_in(state: &CoordinatorState, now: SystemTime) -> bool {
        state.approver_seen_at.is_some_and(|seen| dates::interval(now, seen) < Self::APPROVER_PRESENCE_WINDOW)
    }

    pub fn nearby_state(&self, now: SystemTime) -> RemoteNearbyPairingState {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        Self::availability(&state, now)
    }

    fn availability(state: &CoordinatorState, now: SystemTime) -> RemoteNearbyPairingState {
        let paused = Self::active_pause(state, now);
        let present = Self::approver_present_in(state, now);
        RemoteNearbyPairingState {
            accepting: present && paused.is_none(),
            approver_present: present,
            paused_until: paused,
        }
    }

    /// Lifts the pause three refusals or expirations in a row started.
    pub async fn resume_nearby(&self, now: SystemTime) {
        {
            let mut state = self.state();
            state.nearby_paused_until = None;
            state.consecutive_nearby_failures = 0;
        }
        self.refresh_availability(now).await;
    }

    /// `observer` hears whether nearby pairing is accepted whenever that changes (it feeds the
    /// Bonjour `np` entry).
    pub fn set_availability_observer(&self, observer: Option<RemotePairingAvailabilityObserver>) {
        let mut state = self.state();
        state.availability_observer = observer;
        state.last_announced_availability = None;
    }

    fn active_pause(state: &CoordinatorState, now: SystemTime) -> Option<SystemTime> {
        state.nearby_paused_until.filter(|until| *until > now)
    }

    async fn refresh_availability(&self, now: SystemTime) {
        let observer = {
            let mut state = self.state();
            let current = Self::availability(&state, now);
            let previous = state.last_announced_availability.replace(current);
            if previous == Some(current) {
                return;
            }
            // The UI also tracks presence during a pause. Bonjour advertises only acceptance.
            state
                .availability_observer
                .clone()
                .filter(|_| previous.is_none_or(|old| old.accepting != current.accepting))
                .map(|observer| (observer, current.accepting))
        };
        self.signal.notify_all();
        if let Some((observer, accepting)) = observer {
            observer(accepting).await;
        }
    }

    /// Presence and pauses end without any request arriving: look again when they do.
    fn schedule_availability_check(&self, state: &mut CoordinatorState, delay: f64) {
        self.schedule_check(state, delay + 0.1);
    }

    /// Deadlines wake the Desktop and the waiting device even if no further calls arrive.
    fn schedule_check(&self, state: &mut CoordinatorState, delay: f64) -> u64 {
        let id = Uuid::new_v4();
        let this = self.this.clone();
        let clock = self.clock.clone();
        let deadline = monotonic_deadline(Duration::from_secs_f64(delay), clock.now());
        let timer = OwnedTask::spawn(async move {
            clock.sleep_until(deadline).await;
            let Some(coordinator) = this.upgrade() else { return };
            let now = (coordinator.wall_clock)();
            coordinator.expire_stale(&mut coordinator.state(), now);
            coordinator.refresh_availability(now).await;
            coordinator.timer_finished(id);
        });
        state.availability_timers.insert(id, timer);
        deadline
    }

    /// A timer that ran leaves the table (a cancelled one is removed by `reset`).
    fn timer_finished(&self, id: Uuid) {
        let finished = self.state().availability_timers.remove(&id);
        drop(finished);
    }

    /// How many availability timers are alive (tests).
    pub fn availability_timer_count(&self) -> usize {
        self.state().availability_timers.len()
    }

    /// `text` without control, format or line/paragraph separator characters (escape sequences,
    /// bidi overrides), trimmed; `None` when nothing printable is left or it is too long.
    pub fn printable(text: &str, maximum_length: usize) -> Option<String> {
        let kept: String = text.chars().filter(|character| !is_unprintable(*character)).collect();
        let cleaned = kept.trim_matches(is_horizontal_whitespace);
        if cleaned.is_empty() || cleaned.graphemes(true).count() > maximum_length {
            return None;
        }
        Some(cleaned.to_owned())
    }

    /// A device asks to pair. Refuses with `forbidden` anything but the open window's secret.
    #[allow(clippy::too_many_arguments)]
    pub fn submit(
        &self,
        session_id: &str,
        secret: &str,
        device_name: &str,
        device_model: &str,
        signing_request_der: &[u8],
        origin: Option<&str>,
        now: SystemTime,
    ) -> TrailResult<RemotePairingRequest> {
        let request_id = format!("req-{}", random_hex(8)?);
        let mut state = self.state();
        // Only attempts at an open window count: a request naming no open session spends nobody's
        // budget, so it cannot lock the person at the Mac out of pairing.
        let Some(mut session) = state
            .sessions
            .values()
            .find(|session| session.session_id == session_id)
            .filter(|session| {
                !session.used && session.expires_at > now && session.failed_attempts < Self::MAXIMUM_FAILED_ATTEMPTS
            })
            .cloned()
        else {
            return Err(Self::refusal("pairing_session_unavailable"));
        };
        state.recent_attempts.retain(|attempt| dates::interval(now, *attempt) <= 60.0);
        if state.recent_attempts.len() >= Self::MAXIMUM_ATTEMPTS_PER_MINUTE {
            return Err(Self::refusal("pairing_rate_limited"));
        }
        state.recent_attempts.push(now);
        if !trail_host::token::constant_time_equal(session.secret.as_bytes(), secret.as_bytes()) {
            session.failed_attempts += 1;
            state.sessions.insert(session.kind, session);
            return Err(Self::refusal("pairing_secret_mismatch"));
        }
        let (device_name, device_model, key_info) =
            Self::parsed_device(device_name, device_model, signing_request_der)?;
        // One device per window: the secret is spent once its request is in.
        session.used = true;
        state.sessions.insert(session.kind, session.clone());
        let pending = RemotePairingRequest {
            request_id,
            kind: match session.kind {
                RemotePairingSecretKind::Qr => RemotePairingKind::Qr,
                RemotePairingSecretKind::Link => RemotePairingKind::Link,
            },
            origin: origin.map(str::to_owned),
            device_name,
            device_model,
            signing_request_der: signing_request_der.to_vec(),
            key_fingerprint: RemoteClientStore::key_fingerprint(&key_info),
            confirmation_code: Self::confirmation_code(secret, &key_info),
            code_verified: false,
            attempts_exhausted: false,
            failed_attempts: 0,
            nearby_deadline: None,
            requested_at: now,
            state: RemotePairingState::Pending,
            state_since: now,
            client_id: None,
            certificate_der: None,
            shown_at: None,
            key_hash: Vec::new(),
            mac_nonce: Vec::new(),
            commitment: Vec::new(),
            device_nonce: Vec::new(),
        };
        state.requests.insert(pending.request_id.clone(), pending.clone());
        if pending.kind == RemotePairingKind::Link {
            self.schedule_check(&mut state, Self::REQUEST_LIFETIME + 0.1);
            self.signal.notify_all();
        }
        Ok(pending)
    }

    /// Step 1 of nearby pairing: a device asks to pair with no secret. The request waits in
    /// `AwaitingReveal` for the device's nonce; the Mac's stays hidden behind its commitment.
    /// `authority_fingerprint` is the 32 raw bytes of the daemon authority's fingerprint.
    pub fn submit_nearby(
        &self,
        device_name: &str,
        device_model: &str,
        signing_request_der: &[u8],
        authority_fingerprint: &[u8],
        origin: Option<&str>,
        now: SystemTime,
    ) -> TrailResult<RemotePairingRequest> {
        let request_id = format!("req-{}", random_hex(8)?);
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        // Cheap refusals first, none spending a budget.
        if Self::active_pause(&state, now).is_some() {
            return Err(Self::refusal("pairing_nearby_paused"));
        }
        if !Self::approver_present_in(&state, now) {
            return Err(Self::refusal("pairing_no_approver"));
        }
        // Busy before any budget: a request turned away because another one is in flight must not
        // spend the minute budget the person at the Mac needs for their own.
        if state
            .requests
            .values()
            .any(|request| request.kind == RemotePairingKind::Nearby && request.state.is_waiting())
        {
            return Err(Self::refusal("pairing_nearby_busy"));
        }
        let address = Self::origin_bucket(origin);
        state.nearby_request_times.retain(|_, times| {
            times.retain(|time| dates::interval(now, *time) < Self::NEARBY_ADDRESS_WINDOW);
            !times.is_empty()
        });
        if state.nearby_request_times.get(&address).map_or(0, Vec::len) >= Self::MAXIMUM_NEARBY_REQUESTS_PER_ADDRESS {
            return Err(Self::refusal("pairing_rate_limited"));
        }
        state.recent_nearby_attempts.retain(|attempt| dates::interval(now, *attempt) <= 60.0);
        if state.recent_nearby_attempts.len() >= Self::MAXIMUM_ATTEMPTS_PER_MINUTE {
            return Err(Self::refusal("pairing_rate_limited"));
        }
        state.recent_nearby_attempts.push(now);
        let (device_name, device_model, key_info) =
            Self::parsed_device(device_name, device_model, signing_request_der)?;
        let key_hash = TrailRemotePairingSAS::key_hash(&key_info);
        let mac_nonce = TrailRemotePairingSAS::make_nonce()?;
        let commitment = TrailRemotePairingSAS::commitment(authority_fingerprint, &key_hash, &mac_nonce)
            .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The pairing commitment could not be made."))?;
        state.nearby_request_times.entry(address).or_default().push(now);
        let request = RemotePairingRequest {
            request_id,
            kind: RemotePairingKind::Nearby,
            origin: origin.map(str::to_owned),
            device_name,
            device_model,
            signing_request_der: signing_request_der.to_vec(),
            key_fingerprint: RemoteClientStore::key_fingerprint(&key_info),
            confirmation_code: String::new(),
            code_verified: false,
            attempts_exhausted: false,
            failed_attempts: 0,
            nearby_deadline: Some(self.schedule_check(&mut state, Self::NEARBY_REVEAL_LIFETIME)),
            requested_at: now,
            state: RemotePairingState::AwaitingReveal,
            state_since: now,
            client_id: None,
            certificate_der: None,
            shown_at: None,
            key_hash,
            mac_nonce,
            commitment,
            device_nonce: Vec::new(),
        };
        state.requests.insert(request.request_id.clone(), request.clone());
        Ok(request)
    }

    /// Step 2 of nearby pairing: the device's nonce arrives and the Mac computes the code.
    /// One reveal per request: a second one, or one after the request expired, is
    /// refused. The request is then `Pending`, for the person at the Mac.
    pub fn reveal(
        &self,
        request_id: &str,
        device_nonce: &[u8],
        authority_fingerprint: &[u8],
        now: SystemTime,
    ) -> TrailResult<RemotePairingRequest> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let Some(mut request) =
            state.requests.get(request_id).filter(|request| request.kind == RemotePairingKind::Nearby).cloned()
        else {
            return Err(Self::no_pending_request(request_id));
        };
        if request.state != RemotePairingState::AwaitingReveal || !request.device_nonce.is_empty() {
            let reason =
                if request.device_nonce.is_empty() { "pairing_reveal_expired" } else { "pairing_reveal_repeated" };
            return Err(Self::refusal(reason));
        }
        if device_nonce.len() != TrailRemotePairingSAS::NONCE_LENGTH {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The device nonce must be 32 bytes."));
        }
        if !TrailRemotePairingSAS::verify(
            &request.commitment,
            authority_fingerprint,
            &request.key_hash,
            &request.mac_nonce,
        ) {
            return Err(Self::refusal("pairing_code_not_ready"));
        }
        let code =
            TrailRemotePairingSAS::code(authority_fingerprint, &request.key_hash, device_nonce, &request.mac_nonce)
                .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The pairing code could not be made."))?;
        request.device_nonce = device_nonce.to_vec();
        request.confirmation_code = code;
        request.state = RemotePairingState::Pending;
        request.state_since = now;
        request.nearby_deadline = Some(self.schedule_check(&mut state, Self::NEARBY_APPROVAL_LIFETIME));
        state.requests.insert(request_id.to_owned(), request.clone());
        self.signal.notify_all();
        Ok(request)
    }

    /// The Desktop displayed the request, or the CLI printed a link request for a person.
    /// Idempotent: the first time stays. A request that is not waiting (unknown, expired,
    /// decided) is refused like a decision on it.
    pub fn mark_shown(&self, request_id: &str, now: SystemTime) -> TrailResult<RemotePairingRequest> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let Some(request) = state
            .requests
            .get_mut(request_id)
            .filter(|request| request.state == RemotePairingState::Pending && request.kind != RemotePairingKind::Qr)
        else {
            return Err(Self::no_pending_request(request_id));
        };
        if request.shown_at.is_none() {
            request.shown_at = Some(now);
            self.signal.notify_all();
        }
        Ok(request.clone())
    }

    /// The device transcribed the Mac's code. This spends it but does not issue a certificate or
    /// restart the approval deadline. A lost response can be reconciled by reading the request.
    pub fn verify_nearby(&self, request_id: &str, code: &str, now: SystemTime) -> TrailResult<RemotePairingRequest> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let Some(request) =
            state.requests.get_mut(request_id).filter(|request| request.kind == RemotePairingKind::Nearby)
        else {
            return Err(Self::no_pending_request(request_id));
        };
        if request.attempts_exhausted {
            return Err(Self::refusal("pairing_rate_limited"));
        }
        if request.state != RemotePairingState::Pending || !request.is_shown() || request.code_verified {
            return Err(Self::refusal("pairing_code_not_ready"));
        }
        if code.len() != 6 || !code.bytes().all(|byte| byte.is_ascii_digit()) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Enter the six digits of the pairing code."));
        }
        if !trail_host::token::constant_time_equal(request.confirmation_code.as_bytes(), code.as_bytes()) {
            request.failed_attempts += 1;
            if request.failed_attempts < Self::MAXIMUM_CODE_ATTEMPTS {
                return Err(Self::refusal("pairing_code_mismatch"));
            }
            request.attempts_exhausted = true;
            request.end(RemotePairingState::Refused, now);
            self.note_nearby_outcome(&mut state, false, now);
            self.signal.notify_all();
            return Err(Self::refusal("pairing_rate_limited"));
        }
        request.code_verified = true;
        request.confirmation_code.zeroize();
        self.signal.notify_all();
        Ok(request.clone())
    }

    /// Cancel only this nearby request. If the Mac has already committed its decision, return it
    /// unchanged so a device that lost that response learns the actual outcome.
    pub fn cancel_nearby(&self, request_id: &str, now: SystemTime) -> TrailResult<RemotePairingRequest> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let Some(request) =
            state.requests.get_mut(request_id).filter(|request| request.kind == RemotePairingKind::Nearby)
        else {
            return Err(Self::no_pending_request(request_id));
        };
        if !request.state.is_waiting() {
            return Ok(request.clone());
        }
        request.end(RemotePairingState::Refused, now);
        let cancelled = request.clone();
        state.deciding.remove(request_id);
        if cancelled.shown_at.is_some() && cancelled.failed_attempts > 0 {
            self.note_nearby_outcome(&mut state, false, now);
        }
        self.signal.notify_all();
        Ok(cancelled)
    }

    /// Local comparison belongs to a link. It never authorizes a nearby request.
    pub fn verify_code(&self, code: &str, request_id: &str, now: SystemTime) -> TrailResult<()> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let Some(request) =
            state.requests.get(request_id).filter(|request| request.state == RemotePairingState::Pending)
        else {
            return Err(Self::no_pending_request(request_id));
        };
        if request.kind == RemotePairingKind::Nearby {
            return Err(Self::refusal("pairing_code_not_ready"));
        }
        if request.kind == RemotePairingKind::Qr
            || trail_host::token::constant_time_equal(request.confirmation_code.as_bytes(), code.as_bytes())
        {
            return Ok(());
        }
        Err(Self::refusal("pairing_code_mismatch"))
    }

    /// The names and the signing request of a device, checked: what both ways in share. The names
    /// reach the Mac's screen and terminal, so they lose control and format characters.
    fn parsed_device(
        device_name: &str,
        device_model: &str,
        signing_request_der: &[u8],
    ) -> TrailResult<(String, String, Vec<u8>)> {
        let (Some(device_name), Some(device_model)) =
            (Self::printable(device_name, 128), Self::printable(device_model, 64))
        else {
            return Err(Self::refusal("pairing_device_name_invalid"));
        };
        let Ok(request) = SigningRequest::parse(signing_request_der) else {
            return Err(Self::refusal("pairing_signing_request_malformed"));
        };
        let Some(point) = request.p256_point().filter(|_| request.is_valid_signature()) else {
            return Err(Self::refusal("pairing_signing_request_invalid"));
        };
        // SubjectPublicKeyInfo DER: what the TLS layer reads from the client certificate too.
        Ok((device_name, device_model, p256_subject_public_key_info(point)))
    }

    pub fn request(&self, request_id: &str, now: SystemTime) -> Option<RemotePairingRequest> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        state.requests.get(request_id).cloned()
    }

    /// Claims a pending request for allowing it, so a second allow or a refuse arriving while the
    /// certificate is issued and saved is turned away.
    pub fn begin_allowing(&self, request_id: &str, now: SystemTime) -> TrailResult<RemotePairingRequest> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let Some(request) = state
            .requests
            .get(request_id)
            .filter(|request| request.state == RemotePairingState::Pending)
            .filter(|_| !state.deciding.contains(request_id))
            .cloned()
        else {
            return Err(Self::no_pending_request(request_id));
        };
        if request.kind == RemotePairingKind::Nearby && !request.code_verified {
            return Err(Self::refusal("pairing_code_not_ready"));
        }
        state.deciding.insert(request_id.to_owned());
        Ok(request)
    }

    /// Gives back a request `begin_allowing` claimed when allowing it failed.
    pub fn abandon_decision(&self, request_id: &str) {
        self.state().deciding.remove(request_id);
    }

    /// Ends every pairing window and waiting request: remote access was turned off.
    pub fn reset(&self) {
        let timers = {
            let mut state = self.state();
            state.sessions.clear();
            for request in state.requests.values_mut() {
                if request.state.is_waiting() {
                    // Expired by the Mac turning access off, not by the person ignoring it: no strike.
                    request.end(RemotePairingState::Expired, (self.wall_clock)());
                }
            }
            state.deciding.clear();
            state.recent_attempts.clear();
            state.recent_nearby_attempts.clear();
            state.approver_seen_at = None;
            state.last_announced_availability = None;
            std::mem::take(&mut state.availability_timers)
        };
        self.signal.notify_all();
        for timer in timers.values() {
            timer.cancel();
        }
    }

    /// Marks a pending request allowed (with the issued certificate) or refused. Allowing needs the
    /// claim from `begin_allowing`; refusing a request being allowed is turned away.
    pub fn decide(
        &self,
        request_id: &str,
        allowed: bool,
        client_id: Option<String>,
        certificate_der: Option<Vec<u8>>,
        now: SystemTime,
    ) -> TrailResult<RemotePairingRequest> {
        self.decide_saving(request_id, allowed, client_id, certificate_der, now, || TrailResult::Ok(()))
            .map(|(request, ())| request)
    }

    /// Recheck at the point of persistence. A cancellation, expiry or reset during issuance can
    /// still win. Once saving starts under the same lock it and the final outcome are indivisible.
    pub(super) fn decide_saving<T, E: From<TrailError>>(
        &self,
        request_id: &str,
        allowed: bool,
        client_id: Option<String>,
        certificate_der: Option<Vec<u8>>,
        now: SystemTime,
        save: impl FnOnce() -> Result<T, E>,
    ) -> Result<(RemotePairingRequest, T), E> {
        let mut state = self.state();
        self.expire_stale(&mut state, now);
        let claimed = state.deciding.contains(request_id);
        let Some(request) = state
            .requests
            .get_mut(request_id)
            .filter(|request| request.state == RemotePairingState::Pending && allowed == claimed)
        else {
            return Err(Self::no_pending_request(request_id).into());
        };
        if allowed && request.kind == RemotePairingKind::Nearby && !request.code_verified {
            return Err(Self::refusal("pairing_code_not_ready").into());
        }
        let saved = save()?;
        request.end(if allowed { RemotePairingState::Allowed } else { RemotePairingState::Refused }, now);
        request.client_id = client_id;
        request.certificate_der = certificate_der;
        let decided = request.clone();
        state.deciding.remove(request_id);
        if decided.kind == RemotePairingKind::Nearby {
            self.note_nearby_outcome(&mut state, allowed, now);
        } else if decided.kind == RemotePairingKind::Qr && allowed {
            self.schedule_check(&mut state, Self::RETENTION);
        }
        self.signal.notify_all();
        Ok((decided, saved))
    }

    /// Six digits from the secret and the device's key: the device computes the same.
    pub fn confirmation_code(secret: &str, subject_public_key_info_der: &[u8]) -> String {
        let mut hasher = Sha256::new();
        hasher.update(secret.as_bytes());
        hasher.update(subject_public_key_info_der);
        let digest = hasher.finalize();
        let value = digest[..4].iter().fold(0u32, |value, &byte| (value << 8) | u32::from(byte));
        format!("{:06}", value % 1_000_000)
    }

    fn expire_stale(&self, state: &mut CoordinatorState, now: SystemTime) {
        let mut strikes = 0;
        let mut expired = false;
        let instant = self.clock.now();
        for request in state.requests.values_mut() {
            if !request.state.is_waiting() {
                continue;
            }
            let lifetime = match (request.kind, request.state) {
                (RemotePairingKind::Nearby, RemotePairingState::AwaitingReveal) => Self::NEARBY_REVEAL_LIFETIME,
                (RemotePairingKind::Nearby, _) => Self::NEARBY_APPROVAL_LIFETIME,
                _ => Self::REQUEST_LIFETIME,
            };
            let elapsed = dates::interval(now, request.state_since);
            if let Some(deadline) = request.nearby_deadline {
                if instant < deadline && elapsed < lifetime {
                    continue;
                }
            } else if elapsed <= lifetime {
                continue;
            }
            let was = request.state;
            request.end(RemotePairingState::Expired, now);
            state.deciding.remove(&request.request_id);
            expired = true;
            // Only a request the person saw (an approver showed its prompt) and ignored is a strike:
            // one revealed but never shown (no approver put it on screen) is not.
            if request.kind == RemotePairingKind::Nearby
                && was == RemotePairingState::Pending
                && request.shown_at.is_some()
            {
                strikes += 1;
            }
        }
        for _ in 0..strikes {
            self.note_nearby_outcome(state, false, now);
        }
        // Finished requests are read once by their device; keep them a while, then drop them.
        let count = state.requests.len();
        state.requests.retain(|_, request| dates::interval(now, request.requested_at) < Self::RETENTION);
        if expired || count != state.requests.len() {
            self.signal.notify_all();
        }
    }

    /// An allowed nearby request clears the strikes; a refused or expired one adds one, and the
    /// third in a row pauses nearby pairing.
    fn note_nearby_outcome(&self, state: &mut CoordinatorState, allowed: bool, now: SystemTime) {
        if allowed {
            state.consecutive_nearby_failures = 0;
            return;
        }
        state.consecutive_nearby_failures += 1;
        if state.consecutive_nearby_failures < Self::NEARBY_FAILURES_BEFORE_PAUSE {
            return;
        }
        state.consecutive_nearby_failures = 0;
        state.nearby_paused_until = Some(dates::adding(now, Self::NEARBY_PAUSE_DURATION));
        self.schedule_availability_check(state, Self::NEARBY_PAUSE_DURATION);
        let this = self.this.clone();
        tokio::spawn(async move {
            if let Some(coordinator) = this.upgrade() {
                coordinator.refresh_availability(now).await;
            }
        });
    }

    /// The key requests are limited by: the address, with an IPv6 address reduced to its /64 (a
    /// host owns a whole /64, so each address in it would otherwise be a fresh budget) and an
    /// IPv4-mapped one to its IPv4 form. Scope ids and brackets are dropped.
    pub fn origin_bucket(origin: Option<&str>) -> String {
        let Some(text) = origin.map(|origin| origin.trim_matches(['[', ']'])).filter(|text| !text.is_empty()) else {
            return "unknown".to_owned();
        };
        let text = text.split_once('%').map_or(text, |(address, _)| address);
        if !text.contains(':') {
            return text.to_owned();
        }
        let Ok(address) = text.parse::<Ipv6Addr>() else { return text.to_owned() };
        let bytes = address.octets();
        if bytes[..10].iter().all(|&byte| byte == 0) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return bytes[12..].iter().map(u8::to_string).collect::<Vec<_>>().join(".");
        }
        format!("v6:{}", lowercase_hex(&bytes[..8]))
    }

    fn no_pending_request(request_id: &str) -> TrailError {
        TrailError::new(TrailErrorCode::TargetNotFound, "No pairing request is waiting with that ID.")
            .detail("reason", "not_listed")
            .detail("requestId", request_id)
    }

    fn refusal(reason: &str) -> TrailError {
        TrailError::new(TrailErrorCode::Forbidden, "The pairing request was refused.").detail("reason", reason)
    }
}

fn sort_by_request_date(requests: &mut [RemotePairingRequest]) {
    requests.sort_by(|left, right| {
        left.requested_at.cmp(&right.requested_at).then_with(|| left.request_id.cmp(&right.request_id))
    });
}

/// Control (Cc), format (Cf), line separator (Zl) and paragraph separator (Zp) characters.
fn is_unprintable(character: char) -> bool {
    if character.is_control() {
        return true;
    }
    matches!(
        u32::from(character),
        0xAD | 0x600..=0x605
            | 0x61C
            | 0x6DD
            | 0x70F
            | 0x890..=0x891
            | 0x8E2
            | 0x180E
            | 0x200B..=0x200F
            | 0x2028..=0x202E
            | 0x2060..=0x2064
            | 0x2066..=0x206F
            | 0xFEFF
            | 0xFFF9..=0xFFFB
            | 0x110BD
            | 0x110CD
            | 0x13430..=0x1343F
            | 0x1BCA0..=0x1BCA3
            | 0x1D173..=0x1D17A
            | 0xE0001
            | 0xE0020..=0xE007F
    )
}

/// The space separators (Zs) and the tab: what trimming a name removes.
fn is_horizontal_whitespace(character: char) -> bool {
    matches!(u32::from(character), 0x9 | 0x20 | 0xA0 | 0x1680 | 0x2000..=0x200B | 0x202F | 0x205F | 0x3000)
}
