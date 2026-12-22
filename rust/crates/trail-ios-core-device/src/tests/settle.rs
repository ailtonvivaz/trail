//! Lit-panel settle policy.

use trail_runtime::ScreenRect;

use crate::IosFoldPanel::{Cover, Inner};
use crate::IosLitPanelBasis::{Drawn, Hinge, Reported};
use crate::IosLitPanelPending::{FoldMoving, NoEvidence};
use crate::IosLitPanelState::{Settled, Transitioning};
use crate::*;

fn panel(role: IosFoldPanel, active: Option<bool>, backlight: &str) -> IosCoreDeviceDisplay {
    IosCoreDeviceDisplay {
        unique_id: role.as_str().to_owned(),
        name: if role == Cover { "LCD" } else { "LCD-1" }.to_owned(),
        screen_id: Some(IosFoldPanelLayout::IPHONE_DUO.screen_id(role)),
        is_active: active,
        backlight: IosCoreDeviceBacklight::from_raw(backlight),
        is_primary: role == Cover,
        is_integrated: true,
        bounds: ScreenRect::new(0.0, 0.0, 1398.0, 2034.0).unwrap(),
        point_scale: 3,
        rotation: IosCoreDeviceDisplayRotation::Rot0,
    }
}

/// The inactive panel stays `activeOn` at rest on Xcode 27.2; the policy must not care.
fn report_with(active: IosFoldPanel, active_backlight: &str, inactive_backlight: &str) -> IosCoreDeviceDisplayReport {
    let one = |role| {
        let lit = active == role;
        panel(role, Some(lit), if lit { active_backlight } else { inactive_backlight })
    };
    IosCoreDeviceDisplayReport { displays: vec![one(Cover), one(Inner)] }
}

fn report(active: IosFoldPanel) -> IosCoreDeviceDisplayReport {
    report_with(active, "activeOn", "activeOn")
}

/// A machine resting closed with the cover reported.
fn closed() -> IosLitPanelSettle {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(0.0, 0.0);
    machine.observe_report(&report(Cover), 0.0);
    machine
}

#[test]
fn a_closed_fold_at_rest_implies_the_cover_and_a_matching_report_earns_the_override() {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(0.0, 0.0);
    assert_eq!(machine.state(0.0), Settled(Cover, Hinge));
    machine.observe_report(&report(Cover), 0.1);
    assert_eq!(machine.state(0.1), Settled(Cover, Reported));
}

#[test]
fn while_the_hinge_moves_the_panel_is_transitioning() {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(0.0, 0.0);
    machine.observe_angle(40.0, 1.0);
    assert_eq!(machine.state(1.2), Transitioning(FoldMoving));
    machine.observe_angle(130.0, 1.5);
    assert_eq!(machine.state(2.0), Transitioning(FoldMoving));
    assert_eq!(machine.state(2.1), Settled(Inner, Hinge));
}

#[test]
fn jitter_within_the_epsilon_is_not_motion() {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(130.0, 0.0);
    machine.observe_angle(130.3, 1.0);
    machine.observe_angle(129.8, 1.1);
    assert_eq!(machine.state(1.2), Settled(Inner, Hinge));
}

#[test]
fn display_active_oscillating_after_a_fold_shows_the_fold_angle_until_it_holds() {
    let mut machine = closed();
    machine.observe_angle(60.0, 0.25);
    machine.observe_angle(130.0, 0.5);
    for (time, panel) in [(0.6, Inner), (1.0, Cover), (1.5, Inner), (2.0, Cover), (2.5, Inner)] {
        machine.observe_report(&report(panel), time);
        assert_ne!(machine.state(time + 0.1), Settled(Cover, Reported));
    }
    assert_eq!(machine.state(1.2), Settled(Inner, Hinge));
    assert_eq!(machine.state(2.9), Settled(Inner, Hinge));
    assert_eq!(machine.state(3.1), Settled(Inner, Reported));
}

#[test]
fn a_report_that_never_settles_leaves_the_fold_angle_in_charge() {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(0.0, 0.0);
    machine.observe_angle(130.0, 0.5);
    let mut time = 0.6;
    let mut panel = Cover;
    while time < 6.0 {
        machine.observe_report(&report(panel), time);
        panel = if panel == Cover { Inner } else { Cover };
        time += 0.3;
    }
    for at in [1.2, 4.0, 6.0] {
        assert_eq!(machine.state(at), Settled(Inner, Hinge));
    }
}

#[test]
fn a_report_naming_a_panel_with_its_backlight_off_is_ignored_for_the_fold_angle() {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(130.0, 0.0);
    machine.observe_report(&report_with(Cover, "off", "activeOn"), 0.0);
    assert_eq!(machine.state(1.0), Settled(Inner, Hinge));
}

#[test]
fn a_reported_panel_disagreeing_with_a_resting_hinge_wins_once_stable() {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(130.0, 0.0);
    machine.observe_report(&report(Inner), 0.0);
    machine.observe_report(&report(Cover), 1.0);
    assert_eq!(machine.state(1.2), Settled(Inner, Hinge));
    assert_eq!(machine.state(1.7), Settled(Cover, Reported));
}

#[test]
fn mid_fold_angles_keep_the_last_implied_panel_and_with_no_evidence_it_is_unknown() {
    let mut machine = IosLitPanelSettle::default();
    assert_eq!(machine.state(0.0), Transitioning(NoEvidence));
    machine.observe_angle(45.0, 0.0);
    assert_eq!(machine.state(1.0), Transitioning(NoEvidence));
    machine.observe_angle(130.0, 1.0);
    machine.observe_angle(45.0, 2.0);
    assert_eq!(machine.state(3.0), Settled(Inner, Hinge));
}

#[test]
fn a_legacy_report_without_activity_changes_nothing() {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(0.0, 0.0);
    let legacy =
        IosCoreDeviceDisplayReport { displays: vec![panel(Cover, None, "unknown"), panel(Inner, None, "unknown")] };
    machine.observe_report(&legacy, 0.0);
    assert_eq!(machine.state(1.0), Settled(Cover, Hinge));
}

#[test]
fn the_opened_panel_confirms_once_it_draws_without_waiting_for_display_active() {
    let mut machine = closed();
    machine.observe_angle(60.0, 1.0);
    machine.observe_angle(130.0, 1.5);
    // Before drawing, still moving; after drawing, settled even with a stale cover report.
    assert_eq!(machine.state(1.55), Transitioning(FoldMoving));
    machine.observe_panel_drawn(Inner, 1.6);
    assert_eq!(machine.state(1.6), Settled(Inner, Drawn));
    // The outgoing cover can keep drawing after the inner panel; it must not undo the switch.
    machine.observe_panel_drawn(Cover, 1.7);
    assert_eq!(machine.state(1.7), Settled(Inner, Drawn));
    machine.observe_report(&report_with(Cover, "activeOn", "activeOn"), 2.0);
    assert_eq!(machine.state(2.0), Settled(Inner, Drawn));
    machine.observe_report(&report(Inner), 3.5);
    assert_eq!(machine.state(3.5), Settled(Inner, Hinge));
    assert_eq!(machine.state(4.2), Settled(Inner, Reported));
}

#[test]
fn closing_confirms_on_the_cover_draw_and_a_stale_inner_report_never_overrides_closed() {
    let mut machine = IosLitPanelSettle::default();
    machine.observe_angle(130.0, 0.0);
    machine.observe_report(&report(Inner), 0.0);
    machine.observe_angle(25.0, 1.0);
    machine.observe_panel_drawn(Cover, 1.1);
    assert_eq!(machine.state(1.1), Transitioning(FoldMoving));
    machine.observe_angle(0.0, 1.3);
    assert_eq!(machine.state(1.3), Settled(Cover, Drawn));

    let mut no_draw = IosLitPanelSettle::default();
    no_draw.observe_angle(130.0, 0.0);
    no_draw.observe_report(&report(Inner), 0.0);
    no_draw.observe_angle(0.0, 1.0);
    assert_eq!(no_draw.state(1.7), Settled(Cover, Hinge));
}

#[test]
fn a_draw_from_before_the_fold_moved_does_not_confirm_the_next_transition() {
    let mut machine = closed();
    machine.observe_panel_drawn(Inner, 2.0);
    assert_eq!(machine.state(2.0), Settled(Cover, Reported));
    machine.observe_angle(130.0, 5.0);
    assert_eq!(machine.state(5.2), Transitioning(FoldMoving));
    assert_eq!(machine.state(5.7), Settled(Cover, Reported));
}

#[test]
fn opened_to_a_mid_angle_a_settled_inner_report_wins_over_the_hinge_hysteresis() {
    let mut machine = closed();
    machine.observe_angle(80.0, 1.0);
    machine.observe_report(&report(Inner), 1.2);
    assert_eq!(machine.state(3.0), Settled(Inner, Reported));
}

#[test]
fn a_panel_draw_stops_deciding_after_its_authority_window() {
    let mut machine = closed();
    machine.observe_angle(130.0, 1.0);
    machine.observe_panel_drawn(Inner, 1.2);
    assert_eq!(machine.state(1.2), Settled(Inner, Drawn));
    assert_eq!(machine.state(6.0), Settled(Cover, Reported));
}

#[test]
fn the_outgoing_cover_drawing_with_the_hinge_open_never_confirms_a_quick_reversal() {
    let mut machine = closed();
    machine.observe_angle(130.0, 1.0);
    machine.observe_panel_drawn(Inner, 1.1);
    machine.observe_panel_drawn(Cover, 1.2);
    machine.observe_angle(60.0, 1.3);
    machine.observe_angle(0.0, 1.4);
    assert_eq!(machine.state(1.4), Transitioning(FoldMoving));
}

#[test]
fn a_stale_cover_report_after_opening_keeps_the_drawn_inner_panel() {
    let mut machine = closed();
    machine.observe_angle(130.0, 1.0);
    machine.observe_panel_drawn(Inner, 1.2);
    assert_eq!(machine.state(1.2), Settled(Inner, Drawn));
    machine.observe_report(&report_with(Cover, "activeOn", "off"), 2.5);
    assert_eq!(machine.state(2.5), Settled(Inner, Drawn));
    machine.observe_report(&report(Inner), 2.7);
    assert_eq!(machine.state(2.7), Settled(Inner, Hinge));
}
