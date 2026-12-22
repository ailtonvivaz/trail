//! The fingerprint and stable ids of a fixed screen. The expected values come from the reference
//! implementation of the protocol run over the same nodes.

mod support;

use support::*;
use trail_runtime::*;

fn screen() -> ScreenRect {
    rect(0.0, 0.0, 393.0, 852.0)
}

fn nodes() -> Vec<PlatformPerceptionNode> {
    use PerceptionRole::*;
    let make = |index, parent, role: PerceptionRole, frame| {
        node(index, parent, role, &format!("AX{}", role.as_str()), frame)
    };
    let mut application = make(0, None, Application, screen());
    application.label = Some("Example App".into());
    let window = make(1, Some(0), Window, screen());
    let mut greeting = make(2, Some(1), Text, rect(20.0, 100.25, 200.0, 24.0));
    greeting.label = Some("Olá, Ada".into());
    let mut name = make(3, Some(1), Text, rect(20.0, 130.75, 200.0, 24.0));
    name.accessibility_identifier = Some("  ".into());
    name.label = Some("Grace".into());
    let mut toggle = make(4, Some(1), Switch, rect(300.0, 200.0, 51.0, 31.0));
    toggle.accessibility_identifier = Some("notify".into());
    toggle.value = Some("1".into());
    toggle.focused = Some(false);
    toggle.checkable = Some(true);
    toggle.checked = Some(true);
    let mut submit = make(5, Some(1), Button, rect(20.25, 700.0, 353.0, 48.5));
    submit.accessibility_identifier = Some("submit".into());
    submit.label = Some("Sign in".into());
    vec![application, window, greeting, name, toggle, submit]
}

fn snapshot(display: Option<ScreenDisplay>) -> PerceptionSnapshot {
    let geometry = ScreenGeometry::new(
        screen(),
        Some(ScreenPixelSize::new(1179, 2556).unwrap()),
        3.0,
        None,
        display,
        None,
    )
    .unwrap();
    build("com.example.app", geometry, nodes())
}

#[test]
fn stable_ids_of_a_fixed_screen() {
    let ids: Vec<_> = snapshot(None)
        .elements
        .into_iter()
        .map(|e| e.stable_id)
        .collect();
    assert_eq!(
        ids,
        [
            "stable-1c4419ec998b041b1cca2e9ff58a3f9fefb3963bb9d388291dfb8e7add9e4773",
            "stable-79c2e859040f7cb36d5d4bdbb4f136d44e45315c441965ade99ecff95775189b",
            "stable-f8f1166f24a1660a76555b02c51e329288ea8349b1637309784b3ecce20535e0",
            "stable-b2da9a2e9e5427aa300369fc1fb162e284581d4490fa619345c20242a2f80df1",
            "stable-dde8803b33bfe1b4b633f0ca8f2c4405b554c404bcc7ab79bc2ae43c1d81c13e",
            "stable-a4920085bf431f2cc25bc84d604883c976fc21290f5f4ca0a7189533ec59f963",
        ]
    );
}

#[test]
fn the_fingerprint_of_a_fixed_screen() {
    assert_eq!(
        snapshot(None).semantic_fingerprint,
        "3aeb04869a1e702a67c49b83e35e0310a531ef213ea49beca7788c4bacf82dcd"
    );
}

#[test]
fn the_display_of_a_foldable_is_part_of_the_fingerprint() {
    let native = ScreenPixelSize::new(1179, 2556).unwrap();
    let display = ScreenDisplay::new(1, 2, Some(DevicePosture::Unfolded), native, 0).unwrap();
    assert_eq!(
        snapshot(Some(display)).semantic_fingerprint,
        "25fe0369f220cdc883d1066157a1823a09219d8c9ca21029d960473bf0df45e2"
    );
}

#[test]
fn a_posture_change_changes_the_fingerprint_of_the_same_tree() {
    let pixels = ScreenPixelSize::new(1398, 2034).unwrap();
    let geometry = |display| {
        ScreenGeometry::new(
            rect(0.0, 0.0, 466.0, 678.0),
            Some(pixels),
            3.0,
            None,
            display,
            None,
        )
        .unwrap()
    };
    let display = |identifier, posture| {
        ScreenDisplay::new(identifier, 2, Some(posture), pixels, 0).unwrap()
    };
    let of = |d| SemanticFingerprint::snapshot("app", &geometry(d), &[]);
    let folded = of(Some(display(1, DevicePosture::Folded)));
    assert_ne!(folded, of(None));
    assert_ne!(folded, of(Some(display(3, DevicePosture::Unfolded))));
}
