//! Nearby pairing: the proof of the code, its attempts and budgets, the pause and the approver.

use crate::support;

use std::sync::{Arc, LazyLock, Mutex};
use std::time::SystemTime;

use support::{adding, refusal, signing_request};
use trail_base::testing::FakeRuntimeClock;
use trail_pairing_proof::DeviceAttempt;
use trail_remote::testing::{TestDeviceKey, check_answer, enter_code};
use trail_remote::{
    RemoteAccessService, RemoteAccessServiceOptions, RemotePairingCoordinator, RemotePairingKind, RemotePairingRequest,
    RemotePairingSecretKind, RemotePairingState,
};

type Coordinator = RemotePairingCoordinator;

const AUTHORITY_FINGERPRINT: [u8; 32] = [7; 32];
static DEVICE: LazyLock<TestDeviceKey> = LazyLock::new(TestDeviceKey::generate);

fn submit(coordinator: &Coordinator, origin: &str, now: SystemTime) -> trail_base::TrailResult<RemotePairingRequest> {
    coordinator.submit_nearby(
        "iPhone de Ada",
        "iPhone18,1",
        &DEVICE.signing_request("iPhone"),
        &AUTHORITY_FINGERPRINT,
        Some(origin),
        now,
    )
}

/// The person enters `code` on the device that asked.
fn enter(
    coordinator: &Coordinator,
    request_id: &str,
    code: &str,
    now: SystemTime,
) -> trail_base::TrailResult<RemotePairingRequest> {
    enter_code(coordinator, request_id, &DEVICE, &AUTHORITY_FINGERPRINT, code, now)
}

async fn ready(now: SystemTime) -> Arc<Coordinator> {
    let coordinator = Coordinator::new();
    coordinator.mark_approver_present(now).await;
    coordinator
}

fn state_of(coordinator: &Coordinator, request: &RemotePairingRequest, now: SystemTime) -> Option<RemotePairingState> {
    coordinator.request(&request.request_id, now).map(|request| request.state)
}

fn allow(coordinator: &Coordinator, request: &RemotePairingRequest, client_id: String, now: SystemTime) {
    let shown = coordinator.mark_shown(&request.request_id, now).unwrap();
    enter(coordinator, &request.request_id, &shown.confirmation_code, now).unwrap();
    coordinator.begin_allowing(&request.request_id, now).unwrap();
    coordinator.decide(&request.request_id, true, Some(client_id), None, now).unwrap();
}

/// A QR pairing on the same coordinator: nearby pairing's limits leave it alone.
fn pair_by_qr(coordinator: &Coordinator, origin: Option<&str>, now: SystemTime) -> RemotePairingRequest {
    let window = coordinator.start_session(RemotePairingSecretKind::Qr, now).unwrap();
    coordinator.submit(&window.session_id, &window.secret, "iPad", "iPad1,1", &signing_request(), origin, now).unwrap()
}

#[tokio::test]
async fn the_code_is_drawn_by_the_mac_and_waits_for_the_persons_entry() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let request = submit(&coordinator, "192.0.2.20", now).unwrap();
    assert_eq!(request.kind, RemotePairingKind::Nearby);
    assert_eq!(request.state, RemotePairingState::Pending);
    assert_eq!(request.confirmation_code.len(), 6);
    assert!(request.confirmation_code.bytes().all(|digit| digit.is_ascii_digit()));
    assert!(!format!("{request:?}").contains(&request.confirmation_code));

    let id = &request.request_id;
    coordinator.mark_shown(id, now).unwrap();
    let verified = enter(&coordinator, id, &request.confirmation_code, now).unwrap();
    assert!(verified.code_verified);
    assert!(verified.confirmation_code.is_empty());
    assert_eq!(verified.state, RemotePairingState::Pending);
    assert_eq!((verified.client_id, verified.certificate_der), (None, None));
    let pending: Vec<String> =
        coordinator.pending_requests(now).into_iter().map(|request| request.request_id).collect();
    assert_eq!(pending, [request.request_id]);
}

#[tokio::test]
async fn the_same_device_and_mac_get_a_new_code_for_each_request() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let mut codes = std::collections::HashSet::new();
    for index in 0..8 {
        let request = submit(&coordinator, &format!("192.0.2.{}", index + 20), now).unwrap();
        coordinator.cancel_nearby(&request.request_id, now).unwrap();
        codes.insert(request.confirmation_code);
    }
    // Eight draws out of a million: two equal pairs do not happen.
    assert!(codes.len() >= 7, "{}", codes.len());
}

#[tokio::test]
async fn a_device_that_met_another_authority_or_holds_another_key_proves_nothing() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let other = TestDeviceKey::generate();
    for (key, authority) in [(&*DEVICE, [8; 32]), (&other, AUTHORITY_FINGERPRINT)] {
        let request = submit(&coordinator, "192.0.2.20", now).unwrap();
        let id = &request.request_id;
        coordinator.mark_shown(id, now).unwrap();
        let after = enter_code(&coordinator, id, key, &authority, &request.confirmation_code, now).unwrap();
        assert!(!after.code_verified);
        assert!(coordinator.begin_allowing(id, now).is_err());
        coordinator.cancel_nearby(id, now).unwrap();
    }
}

#[tokio::test]
async fn a_request_waits_120_seconds_for_the_person_and_then_expires() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let request = submit(&coordinator, "192.0.2.20", now).unwrap();
    assert_eq!(state_of(&coordinator, &request, adding(now, 119.0)), Some(RemotePairingState::Pending));
    assert_eq!(state_of(&coordinator, &request, adding(now, 121.0)), Some(RemotePairingState::Expired));
}

#[tokio::test]
async fn one_nearby_request_is_taken_at_a_time_and_the_qr_does_not_use_its_slot() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let first = submit(&coordinator, "192.0.2.20", now).unwrap();
    assert_eq!(refusal(submit(&coordinator, "192.0.2.21", now)).as_deref(), Some("pairing_nearby_busy"));

    assert_eq!(pair_by_qr(&coordinator, Some("192.0.2.22"), now).kind, RemotePairingKind::Qr);

    // The slot frees when the request ends.
    coordinator.decide(&first.request_id, false, None, None, now).unwrap();
    submit(&coordinator, "192.0.2.21", now).unwrap();
}

#[tokio::test]
async fn each_source_address_gets_three_nearby_requests_every_ten_minutes() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    for index in 0..Coordinator::MAXIMUM_NEARBY_REQUESTS_PER_ADDRESS {
        let request = submit(&coordinator, "192.0.2.20", now).unwrap();
        // Allowed ones clear the strikes, so only the address budget is under test.
        allow(&coordinator, &request, format!("c{index}"), now);
    }
    assert_eq!(refusal(submit(&coordinator, "192.0.2.20", now)).as_deref(), Some("pairing_rate_limited"));
    // Another address is not affected.
    submit(&coordinator, "192.0.2.21", now).unwrap();

    // The window slides: ten minutes later the first address is accepted again.
    let later = adding(now, Coordinator::NEARBY_ADDRESS_WINDOW + 1.0);
    coordinator.mark_approver_present(later).await;
    submit(&coordinator, "192.0.2.20", later).unwrap();
}

#[tokio::test]
async fn nearby_attempts_have_their_own_per_minute_budget_and_never_spend_the_qrs() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let mut last = None;
    for index in 0..=Coordinator::MAXIMUM_ATTEMPTS_PER_MINUTE {
        // Malformed requests are refused, but each one is an attempt.
        let origin = format!("192.0.2.{index}");
        last = refusal(coordinator.submit_nearby("x", "y", &[1], &AUTHORITY_FINGERPRINT, Some(&origin), now));
    }
    assert_eq!(last.as_deref(), Some("pairing_rate_limited"));
    pair_by_qr(&coordinator, None, now);
}

#[tokio::test]
async fn three_refusals_in_a_row_pause_nearby_pairing_until_it_is_resumed() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    for index in 0..Coordinator::NEARBY_FAILURES_BEFORE_PAUSE {
        let request = submit(&coordinator, &format!("192.0.2.{}", index + 30), now).unwrap();
        coordinator.decide(&request.request_id, false, None, None, now).unwrap();
    }
    assert_eq!(refusal(submit(&coordinator, "192.0.2.99", now)).as_deref(), Some("pairing_nearby_paused"));
    let state = coordinator.nearby_state(now);
    assert!(!state.accepting);
    assert_eq!(state.paused_until, Some(adding(now, Coordinator::NEARBY_PAUSE_DURATION)));

    pair_by_qr(&coordinator, None, now);

    coordinator.resume_nearby(now).await;
    assert!(coordinator.nearby_state(now).accepting);
    submit(&coordinator, "192.0.2.99", now).unwrap();
}

/// A request the person is shown and lets expire; `clock` moves past its life.
async fn ignore(coordinator: &Coordinator, origin: &str, clock: &mut SystemTime) {
    let request = submit(coordinator, origin, *clock).unwrap();
    coordinator.mark_shown(&request.request_id, *clock).unwrap();
    *clock = adding(*clock, Coordinator::NEARBY_APPROVAL_LIFETIME + 1.0);
    coordinator.mark_approver_present(*clock).await;
}

#[tokio::test]
async fn requests_seen_and_left_to_expire_are_strikes_and_an_allowed_one_clears_them() {
    let mut clock = SystemTime::now();
    let coordinator = ready(clock).await;
    // Two ignored prompts, then an allowed request, then two more: no pause.
    ignore(&coordinator, "192.0.2.1", &mut clock).await;
    ignore(&coordinator, "192.0.2.2", &mut clock).await;
    let good = submit(&coordinator, "192.0.2.3", clock).unwrap();
    allow(&coordinator, &good, "c".to_owned(), clock);
    ignore(&coordinator, "192.0.2.4", &mut clock).await;
    ignore(&coordinator, "192.0.2.5", &mut clock).await;
    assert_eq!(coordinator.nearby_state(clock).paused_until, None);
    // The third in a row pauses.
    ignore(&coordinator, "192.0.2.6", &mut clock).await;
    assert!(coordinator.nearby_state(clock).paused_until.is_some());
}

#[tokio::test]
async fn requests_never_shown_are_no_strike_and_marking_one_shown_keeps_the_first_time() {
    let mut clock = SystemTime::now();
    let coordinator = ready(clock).await;
    // No approver put the prompt up: the person never saw it, so expiring is no strike.
    for round in 0..6 {
        let request = submit(&coordinator, &format!("192.0.2.{}", round + 1), clock).unwrap();
        assert!(coordinator.request(&request.request_id, clock).is_some_and(|request| request.shown_at.is_none()));
        clock = adding(clock, Coordinator::NEARBY_APPROVAL_LIFETIME + 1.0);
        coordinator.mark_approver_present(clock).await;
        assert_eq!(coordinator.nearby_state(clock).paused_until, None);
    }
    let request = submit(&coordinator, "192.0.2.101", clock).unwrap();
    let first = coordinator.mark_shown(&request.request_id, clock).unwrap();
    let later = adding(clock, 5.0);
    let second = coordinator.mark_shown(&request.request_id, later).unwrap();
    assert_eq!(first.shown_at, Some(clock));
    assert_eq!(second.shown_at, Some(clock));
    assert!(coordinator.mark_shown("req-unknown", later).is_err());
}

#[tokio::test]
async fn a_request_turned_away_as_busy_does_not_spend_the_minute_budget() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    submit(&coordinator, "192.0.2.1", now).unwrap();
    for index in 0..Coordinator::MAXIMUM_ATTEMPTS_PER_MINUTE * 2 {
        let turned_away = submit(&coordinator, &format!("192.0.2.{}", index + 100), now);
        assert_eq!(refusal(turned_away).as_deref(), Some("pairing_nearby_busy"));
    }
    let later = adding(now, Coordinator::NEARBY_APPROVAL_LIFETIME + 1.0);
    coordinator.mark_approver_present(later).await;
    submit(&coordinator, "192.0.2.9", later).unwrap();
}

#[tokio::test]
async fn ipv6_addresses_share_a_budget_per_64_and_mapped_ones_count_as_ipv4() {
    let bucket = |origin| Coordinator::origin_bucket(Some(origin));
    assert_eq!(bucket("fd00:1:2:3::1"), bucket("fd00:1:2:3:aaaa:bbbb:cccc:dddd%en0"));
    assert_ne!(bucket("fd00:1:2:3::1"), bucket("fd00:1:2:4::1"));
    assert_eq!(bucket("::ffff:192.0.2.5"), "192.0.2.5");
    assert_eq!(Coordinator::origin_bucket(None), "unknown");

    let now = SystemTime::now();
    let coordinator = ready(now).await;
    for index in 0..Coordinator::MAXIMUM_NEARBY_REQUESTS_PER_ADDRESS {
        let request = submit(&coordinator, &format!("fd00:1:2:3::{}", index + 1), now).unwrap();
        allow(&coordinator, &request, format!("c{index}"), now);
    }
    assert_eq!(refusal(submit(&coordinator, "fd00:1:2:3::99", now)).as_deref(), Some("pairing_rate_limited"));
}

#[tokio::test]
async fn availability_timers_leave_the_table_on_reset() {
    let coordinator = Coordinator::new();
    coordinator.set_availability_observer(Some(Arc::new(|_| Box::pin(async {}))));
    coordinator.mark_approver_present(SystemTime::now()).await;
    assert_eq!(coordinator.availability_timer_count(), 1);
    coordinator.reset();
    assert_eq!(coordinator.availability_timer_count(), 0);
}

#[tokio::test]
async fn without_an_approver_there_is_no_nearby_pairing_and_presence_lasts_ten_seconds() {
    let now = SystemTime::now();
    let coordinator = Coordinator::new();
    assert_eq!(refusal(submit(&coordinator, "192.0.2.20", now)).as_deref(), Some("pairing_no_approver"));
    coordinator.mark_approver_present(now).await;
    assert!(coordinator.nearby_state(adding(now, 9.0)).accepting);
    let stale = adding(now, Coordinator::APPROVER_PRESENCE_WINDOW + 1.0);
    assert!(!coordinator.nearby_state(stale).accepting);
    assert_eq!(refusal(submit(&coordinator, "192.0.2.20", stale)).as_deref(), Some("pairing_no_approver"));
}

#[tokio::test]
async fn turning_remote_access_off_expires_waiting_requests_and_forgets_the_approver() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let waiting = submit(&coordinator, "192.0.2.20", now).unwrap();
    coordinator.reset();
    assert_eq!(state_of(&coordinator, &waiting, now), Some(RemotePairingState::Expired));
    assert!(coordinator.pending_requests(now).is_empty());
    assert_eq!(refusal(submit(&coordinator, "192.0.2.22", now)).as_deref(), Some("pairing_no_approver"));
    // Switching off is not the person ignoring requests: no pause.
    assert_eq!(coordinator.nearby_state(now).paused_until, None);
}

#[tokio::test]
async fn the_observer_hears_once_when_nearby_pairing_becomes_available() {
    let heard = Arc::new(Mutex::new(Vec::new()));
    let coordinator = Coordinator::new();
    let record = heard.clone();
    coordinator.set_availability_observer(Some(Arc::new(move |accepting| {
        let record = record.clone();
        Box::pin(async move { record.lock().unwrap().push(accepting) })
    })));
    coordinator.mark_approver_present(SystemTime::now()).await;
    coordinator.mark_approver_present(SystemTime::now()).await;
    assert_eq!(*heard.lock().unwrap(), [true]);
}

fn wrong_code(code: &str) -> &'static str {
    if code == "000000" { "000001" } else { "000000" }
}

#[tokio::test]
async fn only_a_shown_request_takes_a_code_and_verifying_never_allows_it() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let request = submit(&coordinator, "192.0.2.20", now).unwrap();
    let (id, code) = (&request.request_id, &request.confirmation_code);
    assert_eq!(refusal(enter(&coordinator, id, code, now)).as_deref(), Some("pairing_code_not_ready"));
    coordinator.mark_shown(id, now).unwrap();
    assert_eq!(refusal(coordinator.begin_allowing(id, now)).as_deref(), Some("pairing_code_not_ready"));
    assert!(coordinator.decide(id, true, Some("client".to_owned()), None, now).is_err());
    assert!(coordinator.verify_code(code, id, now).is_err());
    let wrong = enter(&coordinator, id, wrong_code(code), now).unwrap();
    assert_eq!((wrong.state, wrong.code_verified), (RemotePairingState::Pending, false));
    assert!(coordinator.begin_allowing(id, now).is_err());

    let verified = enter(&coordinator, id, code, now).unwrap();
    assert_eq!(coordinator.request(id, now), Some(verified));
    assert_eq!(refusal(enter(&coordinator, id, code, now)).as_deref(), Some("pairing_code_not_ready"));
    assert!(coordinator.verify_code(code, id, now).is_err());
    let refused = coordinator.decide(id, false, None, None, now).unwrap();
    assert_eq!(refused.state, RemotePairingState::Refused);
    assert!(coordinator.begin_allowing(id, now).is_err());
}

#[tokio::test]
async fn three_wrong_entries_end_the_request_and_count_as_one_refusal() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    for index in 0..Coordinator::NEARBY_FAILURES_BEFORE_PAUSE {
        let request = submit(&coordinator, &format!("192.0.2.{}", index + 10), now).unwrap();
        let (id, code) = (&request.request_id, &request.confirmation_code);
        coordinator.mark_shown(id, now).unwrap();
        for expected in [RemotePairingState::Pending, RemotePairingState::Pending, RemotePairingState::Refused] {
            assert_eq!(enter(&coordinator, id, wrong_code(code), now).unwrap().state, expected);
        }
        assert_eq!(refusal(enter(&coordinator, id, code, now)).as_deref(), Some("pairing_rate_limited"));
        let end = coordinator.request(id, now).unwrap();
        assert!(end.attempts_exhausted);
        assert!(!end.code_verified);
        assert!(end.confirmation_code.is_empty());
        assert!(coordinator.pending_requests(now).is_empty());
        assert!(coordinator.begin_allowing(id, now).is_err());
    }
    assert_eq!(refusal(submit(&coordinator, "192.0.2.50", now)).as_deref(), Some("pairing_nearby_paused"));
    pair_by_qr(&coordinator, None, now);
}

#[tokio::test]
async fn an_attempt_is_spent_when_it_starts_whatever_the_device_does_next() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    for index in 0..Coordinator::NEARBY_FAILURES_BEFORE_PAUSE {
        let request = submit(&coordinator, &format!("192.0.2.{}", index + 10), now).unwrap();
        let id = &request.request_id;
        coordinator.mark_shown(id, now).unwrap();
        // A message that is none tells nothing, so it costs nothing.
        for _ in 0..5 {
            let malformed = coordinator.begin_attempt(id, &[1, 2, 3], now).unwrap_err();
            assert_eq!(malformed.code, trail_base::TrailErrorCode::InvalidArgument);
        }
        for number in 1..=Coordinator::MAXIMUM_CODE_ATTEMPTS {
            let (_, message) = DeviceAttempt::start(wrong_code(&request.confirmation_code)).unwrap();
            assert_eq!(coordinator.begin_attempt(id, &message, now).unwrap().number, number);
        }
        // Even with the right code, a fourth finds the request over.
        assert_eq!(
            refusal(enter(&coordinator, id, &request.confirmation_code, now)).as_deref(),
            Some("pairing_rate_limited")
        );
        assert!(coordinator.request(id, now).unwrap().attempts_exhausted);
    }
    assert!(coordinator.nearby_state(now).paused_until.is_some());
}

#[tokio::test]
async fn attempts_left_open_count_for_the_pause_when_the_request_is_cancelled() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    for index in 0..Coordinator::NEARBY_FAILURES_BEFORE_PAUSE {
        let request = submit(&coordinator, &format!("192.0.2.{}", index + 10), now).unwrap();
        coordinator.mark_shown(&request.request_id, now).unwrap();
        let (_, message) = DeviceAttempt::start("000000").unwrap();
        coordinator.begin_attempt(&request.request_id, &message, now).unwrap();
        coordinator.cancel_nearby(&request.request_id, now).unwrap();
    }
    assert!(coordinator.nearby_state(now).paused_until.is_some());
}

#[tokio::test]
async fn one_attempt_is_open_at_a_time_and_its_proof_is_taken_once() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let request = submit(&coordinator, "192.0.2.20", now).unwrap();
    let (id, code) = (&request.request_id, &request.confirmation_code);
    coordinator.mark_shown(id, now).unwrap();
    let begin = || {
        let (attempt, message) = DeviceAttempt::start(code).unwrap();
        let begun = coordinator.begin_attempt(id, &message, now).unwrap();
        let proof = check_answer(attempt, &DEVICE, &AUTHORITY_FINGERPRINT, id, begun.number, &begun.proof).unwrap();
        (begun.number, proof)
    };
    let finish = |number, proof: &[u8]| refusal(coordinator.finish_attempt(id, number, proof, now));
    let (first, first_proof) = begin();
    let (second, second_proof) = begin();
    // The second attempt ended the first, whose proof is good for nothing now.
    assert_eq!(finish(first, &first_proof).as_deref(), Some("pairing_code_not_ready"));
    assert_eq!(finish(second, &first_proof).as_deref(), Some("pairing_code_mismatch"));
    // A refused proof used the attempt up.
    assert_eq!(finish(second, &second_proof).as_deref(), Some("pairing_code_not_ready"));
    assert!(!coordinator.request(id, now).unwrap().code_verified);

    let (third, third_proof) = begin();
    assert!(coordinator.finish_attempt(id, third, &third_proof, now).unwrap().code_verified);
    assert_eq!(finish(third, &third_proof).as_deref(), Some("pairing_code_not_ready"));
}

#[tokio::test]
async fn cancellation_is_idempotent_and_wins_until_the_mac_commits_its_decision() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let first = submit(&coordinator, "192.0.2.20", now).unwrap();
    let cancelled = coordinator.cancel_nearby(&first.request_id, now).unwrap();
    assert_eq!(cancelled.state, RemotePairingState::Refused);
    assert!(coordinator.mark_shown(&first.request_id, now).is_err());

    let second = submit(&coordinator, "192.0.2.20", now).unwrap();
    let id = &second.request_id;
    let code = second.confirmation_code.clone();
    assert_eq!(coordinator.cancel_nearby(&first.request_id, now).unwrap(), cancelled);
    assert!(enter(&coordinator, &first.request_id, &code, now).is_err());
    coordinator.mark_shown(id, now).unwrap();
    enter(&coordinator, id, &code, now).unwrap();
    coordinator.begin_allowing(id, now).unwrap();
    let cancelled = coordinator.cancel_nearby(id, now).unwrap();
    assert_eq!(cancelled.state, RemotePairingState::Refused);
    assert!(coordinator.decide(id, true, Some("late".to_owned()), None, now).is_err());
    assert_eq!(coordinator.cancel_nearby(id, now).unwrap(), cancelled);

    let last = submit(&coordinator, "192.0.2.20", now).unwrap();
    allow(&coordinator, &last, "client".to_owned(), now);
    let allowed = coordinator.cancel_nearby(&last.request_id, now).unwrap();
    assert_eq!(allowed.state, RemotePairingState::Allowed);
    assert_eq!(allowed.client_id.as_deref(), Some("client"));
    assert!(allowed.code_verified);
    assert!(coordinator.begin_allowing(&last.request_id, now).is_err());
    let qr = pair_by_qr(&coordinator, None, now);
    assert!(coordinator.cancel_nearby(&qr.request_id, now).is_err());
    assert!(enter(&coordinator, &qr.request_id, &code, now).is_err());
}

#[tokio::test]
async fn verification_never_extends_the_deadline_even_while_issuing_a_certificate() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let request = submit(&coordinator, "192.0.2.20", now).unwrap();
    let id = &request.request_id;
    let code = request.confirmation_code.clone();
    coordinator.mark_shown(id, now).unwrap();
    let before = adding(now, Coordinator::NEARBY_APPROVAL_LIFETIME - 1.0);
    enter(&coordinator, id, &code, before).unwrap();
    coordinator.begin_allowing(id, before).unwrap();
    let deadline = adding(now, Coordinator::NEARBY_APPROVAL_LIFETIME);
    assert!(coordinator.decide(id, true, Some("late".to_owned()), None, deadline).is_err());
    let expired = coordinator.cancel_nearby(id, deadline).unwrap();
    assert_eq!(expired.state, RemotePairingState::Expired);
    assert_eq!((expired.client_id, expired.certificate_der), (None, None));
}

#[tokio::test]
async fn disabling_remote_access_while_issuing_discards_the_verified_request() {
    let now = SystemTime::now();
    let coordinator = ready(now).await;
    let request = submit(&coordinator, "192.0.2.20", now).unwrap();
    let id = &request.request_id;
    let code = request.confirmation_code.clone();
    coordinator.mark_shown(id, now).unwrap();
    enter(&coordinator, id, &code, now).unwrap();
    coordinator.begin_allowing(id, now).unwrap();
    coordinator.reset();
    assert!(coordinator.decide(id, true, Some("late".to_owned()), None, now).is_err());
    let expired = coordinator.request(id, now).unwrap();
    assert_eq!(expired.state, RemotePairingState::Expired);
    assert_eq!((expired.client_id, expired.certificate_der), (None, None));
}

#[tokio::test]
async fn the_monotonic_deadline_wakes_the_observer_even_when_the_wall_clock_stops() {
    let now = SystemTime::now();
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let coordinator = Coordinator::with_clocks(clock.clone(), Arc::new(move || now));
    let directory = tempfile::tempdir().unwrap();
    let mut options = RemoteAccessServiceOptions::new(directory.path(), None);
    options.pairing = coordinator.clone();
    let service = RemoteAccessService::new(options);
    coordinator.mark_approver_present(now).await;
    let request = submit(&coordinator, "192.0.2.20", now).unwrap();
    let id = &request.request_id;
    let code = request.confirmation_code.clone();
    coordinator.mark_shown(id, now).unwrap();
    let mut changes = service.changes();
    clock.advance_to_sleep_until(120_000_000_000).await;
    assert_eq!(changes.next().await, Some(()));
    assert!(enter(&coordinator, id, &code, now).is_err());
    let expired = coordinator.request(id, now).unwrap();
    assert_eq!(expired.state, RemotePairingState::Expired);
    assert!(expired.confirmation_code.is_empty());
}
