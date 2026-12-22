use trail_stream::{
    FrameEvidence, ProbeVerdict, ScreenStreamStallAction as Action, ScreenStreamStallPolicy,
    ScreenStreamStallReason as Reason, ScreenStreamStallTiming,
};

const SILENCE: u64 = 100;
const PROBE_TIMEOUT: u64 = 40;
const ANSWER_WINDOW: u64 = 10;
const COOLDOWN: u64 = 500;

fn timing(picture_after_probe_means_stall: bool) -> ScreenStreamStallTiming {
    ScreenStreamStallTiming {
        silence_nanoseconds: SILENCE,
        probe_timeout_nanoseconds: PROBE_TIMEOUT,
        answer_window_nanoseconds: ANSWER_WINDOW,
        screen_differs_cooldown_nanoseconds: COOLDOWN,
        picture_after_probe_means_stall,
    }
}

fn policy(picture_after_probe_means_stall: bool) -> ScreenStreamStallPolicy {
    ScreenStreamStallPolicy::new(timing(picture_after_probe_means_stall), 0)
}

#[test]
fn silence_below_the_threshold_does_nothing_and_reaching_it_probes() {
    let mut policy = policy(false);
    assert_eq!(policy.next_evaluation(0), SILENCE);
    assert_eq!(policy.evaluate(SILENCE - 1), Action::None);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    assert_eq!(policy.next_evaluation(SILENCE), SILENCE + PROBE_TIMEOUT);
}

#[test]
fn a_frame_before_the_silence_elapses_pushes_the_deadline() {
    let mut policy = policy(false);
    policy.note_frame(FrameEvidence::Picture, 60);
    assert_eq!(policy.next_evaluation(60), 60 + SILENCE);
    assert_eq!(policy.evaluate(SILENCE), Action::None);
    assert_eq!(policy.evaluate(60 + SILENCE), Action::Probe);
}

#[test]
fn an_unanswered_probe_restarts_the_stream_when_the_timeout_elapses() {
    let mut policy = policy(false);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    assert_eq!(policy.evaluate(SILENCE + PROBE_TIMEOUT - 1), Action::None);
    assert_eq!(
        policy.evaluate(SILENCE + PROBE_TIMEOUT),
        Action::Restart(Reason::ProbeUnanswered)
    );
}

#[test]
fn an_unchanged_verdict_returns_to_silence_counting_without_a_restart() {
    let mut policy = policy(false);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    policy.note_probe_verdict(ProbeVerdict::Unchanged, SILENCE + 5);
    assert_eq!(policy.evaluate(SILENCE + 5), Action::None);
    assert_eq!(policy.next_evaluation(SILENCE + 5), SILENCE + 5 + SILENCE);
    assert_eq!(policy.evaluate(SILENCE + PROBE_TIMEOUT), Action::None);
    assert_eq!(policy.evaluate(SILENCE + 5 + SILENCE), Action::Probe);
}

#[test]
fn a_differs_verdict_restarts_and_a_second_one_inside_the_cooldown_does_not_loop() {
    let mut policy = policy(false);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    policy.note_probe_verdict(ProbeVerdict::Differs, SILENCE);
    assert_eq!(policy.next_evaluation(SILENCE), SILENCE);
    assert_eq!(
        policy.evaluate(SILENCE),
        Action::Restart(Reason::ScreenDiffers)
    );

    // Next generation inside the cooldown: differs is swallowed.
    let second = 2 * SILENCE;
    assert_eq!(policy.evaluate(second), Action::Probe);
    policy.note_probe_verdict(ProbeVerdict::Differs, second);
    assert_eq!(policy.evaluate(second), Action::None);

    // Outside the cooldown: restarts again.
    let third = SILENCE + COOLDOWN + SILENCE;
    assert_eq!(policy.evaluate(third), Action::Probe);
    policy.note_probe_verdict(ProbeVerdict::Differs, third);
    assert_eq!(
        policy.evaluate(third),
        Action::Restart(Reason::ScreenDiffers)
    );
}

#[test]
fn a_picture_after_a_differs_restart_makes_the_next_stop_a_real_one() {
    let mut policy = policy(false);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    policy.note_probe_verdict(ProbeVerdict::Differs, SILENCE);
    assert_eq!(
        policy.evaluate(SILENCE),
        Action::Restart(Reason::ScreenDiffers)
    );

    // A new image arrives, then the stream stops again inside the cooldown.
    policy.note_frame(FrameEvidence::Picture, SILENCE + 1);
    let second = 2 * SILENCE + 1;
    assert!(second - SILENCE < COOLDOWN);
    assert_eq!(policy.evaluate(second), Action::Probe);
    policy.note_probe_verdict(ProbeVerdict::Differs, second);
    assert_eq!(
        policy.evaluate(second),
        Action::Restart(Reason::ScreenDiffers)
    );
}

#[test]
fn a_verdict_without_a_pending_probe_is_ignored() {
    let mut policy = policy(false);
    policy.note_probe_verdict(ProbeVerdict::Differs, 5);
    assert_eq!(policy.evaluate(5), Action::None);
}

#[test]
fn a_picture_frame_inside_the_answer_window_after_a_probe_is_a_stall() {
    let mut policy = policy(true);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    policy.note_frame(FrameEvidence::Picture, SILENCE + 3);
    assert_eq!(
        policy.evaluate(SILENCE + 3),
        Action::Restart(Reason::ScreenDiffers)
    );
}

#[test]
fn a_liveness_frame_inside_the_window_answers_the_probe() {
    let mut policy = policy(true);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    policy.note_frame(FrameEvidence::Liveness, SILENCE + 3);
    assert_eq!(policy.next_evaluation(SILENCE + 3), SILENCE + ANSWER_WINDOW);
    assert_eq!(policy.evaluate(SILENCE + 3), Action::None);
    assert_eq!(policy.evaluate(SILENCE + ANSWER_WINDOW), Action::None);
    // Probe closed: no restart even after the probe timeout.
    assert_eq!(policy.evaluate(SILENCE + PROBE_TIMEOUT + 1), Action::None);
}

#[test]
fn a_picture_after_a_liveness_answer_inside_the_window_is_still_a_stall() {
    let mut policy = policy(true);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    policy.note_frame(FrameEvidence::Liveness, SILENCE + 2);
    policy.note_frame(FrameEvidence::Picture, SILENCE + 4);
    assert_eq!(
        policy.evaluate(SILENCE + 4),
        Action::Restart(Reason::ScreenDiffers)
    );
}

#[test]
fn a_frame_outside_the_answer_window_is_ordinary_activity() {
    let mut policy = policy(true);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    let late = SILENCE + ANSWER_WINDOW + 1;
    policy.note_frame(FrameEvidence::Picture, late);
    assert_eq!(policy.evaluate(late), Action::None);
    assert_eq!(policy.next_evaluation(late), late + SILENCE);
}

#[test]
fn without_the_picture_rule_any_frame_after_a_probe_answers_it() {
    for evidence in [FrameEvidence::Liveness, FrameEvidence::Picture] {
        let mut policy = policy(false);
        assert_eq!(policy.evaluate(SILENCE), Action::Probe);
        policy.note_frame(evidence, SILENCE + 3);
        assert_eq!(policy.evaluate(SILENCE + 3), Action::None);
        assert_eq!(policy.next_evaluation(SILENCE + 3), SILENCE + 3 + SILENCE);
        assert_eq!(policy.evaluate(SILENCE + PROBE_TIMEOUT), Action::None);
    }
}

#[test]
fn reset_clears_a_pending_probe_and_restarts_silence_counting() {
    let mut policy = policy(false);
    assert_eq!(policy.evaluate(SILENCE), Action::Probe);
    policy.reset(120);
    assert_eq!(policy.evaluate(SILENCE + PROBE_TIMEOUT), Action::None);
    assert_eq!(policy.next_evaluation(120), 120 + SILENCE);
    assert_eq!(policy.evaluate(120 + SILENCE), Action::Probe);
}

#[test]
fn the_next_evaluation_saturates_instead_of_overflowing() {
    let policy = ScreenStreamStallPolicy::new(timing(false), u64::MAX - 1);
    assert_eq!(policy.next_evaluation(u64::MAX - 1), u64::MAX);
}
