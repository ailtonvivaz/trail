//! Building canonical snapshots: identity, validation, readiness, flags and activation points.

mod support;

use support::*;
use trail_base::TrailErrorCode;
use trail_runtime::*;

const APP: &str = "app.vivaz.sample";

fn small(
    index: usize,
    parent: Option<usize>,
    role: PerceptionRole,
    platform_role: &str,
) -> PlatformPerceptionNode {
    node(index, parent, role, platform_role, rect(0.0, 0.0, 10.0, 10.0))
}

fn observation(nodes: Vec<PlatformPerceptionNode>) -> PlatformPerceptionObservation {
    PlatformPerceptionObservation::new(APP, geometry(393.0, 852.0, 3.0), nodes)
}

fn root() -> PlatformPerceptionNode {
    small(0, None, PerceptionRole::Application, "Application")
}

#[test]
fn builder_assigns_node_identity_and_preserves_duplicate_identifiers() {
    let mut first = small(1, Some(0), PerceptionRole::Button, "Button");
    first.accessibility_identifier = Some("duplicated".into());
    first.label = Some("Continuar 🚀".into());
    let mut second = small(2, Some(0), PerceptionRole::Button, "Button");
    second.accessibility_identifier = Some("duplicated".into());
    second.label = Some("Cancelar".into());
    let text = small(3, Some(2), PerceptionRole::Text, "StaticText");

    let snapshot = build_observation(observation(vec![root(), first, second, text]));

    let ids: Vec<_> = snapshot.elements.iter().map(|e| e.element_id.as_str()).collect();
    assert_eq!(ids, ["node-0", "node-1", "node-2", "node-3"]);
    let parents: Vec<_> = snapshot
        .elements
        .iter()
        .map(|e| e.parent_element_id.as_deref())
        .collect();
    assert_eq!(parents, [None, Some("node-0"), Some("node-0"), Some("node-2")]);
    let depths: Vec<_> = snapshot.elements.iter().map(|e| e.depth).collect();
    assert_eq!(depths, [0, 1, 1, 2]);
    assert_eq!(snapshot.elements[1].accessibility_identifier.as_deref(), Some("duplicated"));
    assert_eq!(snapshot.elements[2].accessibility_identifier.as_deref(), Some("duplicated"));
    assert_eq!(snapshot.elements[1].label.as_deref(), Some("Continuar 🚀"));
    assert_eq!(snapshot.quality, PerceptionQuality::Complete);
}

#[test]
fn parents_must_precede_children_and_indices_must_be_contiguous() {
    let cases = [
        vec![small(1, None, PerceptionRole::Application, "Application")],
        vec![root(), small(1, Some(1), PerceptionRole::Button, "Button")],
        vec![
            root(),
            small(1, Some(0), PerceptionRole::Button, "Button"),
            small(2, Some(0), PerceptionRole::Button, "Button"),
            small(3, Some(1), PerceptionRole::Text, "StaticText"),
        ],
    ];
    for nodes in cases {
        let error = try_build(observation(nodes)).unwrap_err();
        assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
    }
}

#[test]
fn truncation_and_bounded_text_are_validated() {
    let mut missing_reason = observation(vec![root()]);
    missing_reason.truncated = true;
    assert!(try_build(missing_reason).is_err());

    let mut oversized = root();
    oversized.label = Some("x".repeat(perception_limits::MAXIMUM_TEXT_BYTES + 1));
    assert!(try_build(observation(vec![oversized])).is_err());
}

#[test]
fn application_identifiers_are_explicit_and_whitespace_free() {
    for invalid in ["  app.vivaz.sample  ", "", "app with space"] {
        assert!(PerceptionRequest::new(invalid).is_err(), "{invalid:?}");
    }
}

// Readiness: whether a screen has finished arriving.

#[derive(Default)]
struct Seed {
    label: Option<&'static str>,
    value: Option<&'static str>,
    identifier: Option<&'static str>,
    x: Option<f64>,
    y: Option<f64>,
    width: Option<f64>,
    height: Option<f64>,
}

fn seeded(index: usize, parent: usize, role: PerceptionRole, seed: Seed) -> PlatformPerceptionNode {
    let frame = rect(
        seed.x.unwrap_or(16.0),
        seed.y.unwrap_or(120.0),
        seed.width.unwrap_or(200.0),
        seed.height.unwrap_or(44.0),
    );
    let mut built = node(index, Some(parent), role, role.as_str(), frame);
    built.label = seed.label.map(str::to_owned);
    built.value = seed.value.map(str::to_owned);
    built.accessibility_identifier = seed.identifier.map(str::to_owned);
    built
}

fn readiness(nodes: Vec<PlatformPerceptionNode>) -> PerceptionReadiness {
    let root = node(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        rect(0.0, 0.0, 400.0, 800.0),
    );
    let mut all = vec![root];
    all.extend(nodes);
    build("app.readiness", geometry(400.0, 800.0, 3.0), all).readiness
}

fn labelled(label: &'static str) -> Seed {
    Seed {
        label: Some(label),
        ..Seed::default()
    }
}

#[test]
fn only_structure_is_blank_and_a_container_identifier_is_not_content() {
    use PerceptionRole::*;
    let container = Seed {
        identifier: Some("android:id/content"),
        ..Seed::default()
    };
    assert_eq!(
        readiness(vec![
            seeded(1, 0, Window, Seed::default()),
            seeded(2, 1, Other, container),
        ]),
        PerceptionReadiness::Blank
    );
    let logo = Seed {
        identifier: Some("LaunchLogo"),
        ..Seed::default()
    };
    assert_eq!(
        readiness(vec![seeded(1, 0, Other, Seed::default()), seeded(2, 1, Image, logo)]),
        PerceptionReadiness::Ready
    );
}

#[test]
fn a_spinner_is_loading_a_progress_bar_is_not_and_text_never_decides() {
    use PerceptionReadiness::{Loading, Ready};
    use PerceptionRole::*;
    let spinner = |seed| readiness(vec![seeded(1, 0, ProgressIndicator, seed)]);
    assert_eq!(spinner(Seed::default()), Loading);
    assert_eq!(
        spinner(Seed {
            value: Some("50%"),
            ..Seed::default()
        }),
        Ready
    );
    // iOS 26.2 spinner: value "1" while animating.
    assert_eq!(
        spinner(Seed {
            value: Some("1"),
            ..labelled("In progress")
        }),
        Loading
    );
    // Words in any language are data, not signals.
    for text in ["Sincronizando…", "Loading..."] {
        assert_eq!(readiness(vec![seeded(1, 0, Text, labelled(text))]), Ready);
    }
    let wrapper = Seed {
        value: Some("busy"),
        identifier: Some("fare-select-loading-wrapper"),
        ..labelled("Um momento, estamos selecionando seu voo.")
    };
    assert_eq!(readiness(vec![seeded(1, 0, Other, wrapper)]), Ready);
    // A spinner scrolled off screen does not hold the screen.
    let below = Seed {
        y: Some(2_000.0),
        ..Seed::default()
    };
    assert_eq!(
        readiness(vec![
            seeded(1, 0, Text, labelled("Trips")),
            seeded(2, 0, ProgressIndicator, below),
        ]),
        Ready
    );
}

#[test]
fn a_screen_sliding_out_past_the_left_edge_over_another_branch_is_transitioning() {
    use PerceptionRole::*;
    let push = || {
        vec![
            seeded(1, 0, Other, Seed::default()),
            seeded(
                2,
                1,
                Button,
                Seed {
                    x: Some(-105.0),
                    width: Some(300.0),
                    ..labelled("Form and focus")
                },
            ),
            seeded(3, 0, Other, Seed::default()),
            seeded(
                4,
                3,
                Text,
                Seed {
                    x: Some(16.0),
                    ..labelled("Profile")
                },
            ),
        ]
    };
    assert_eq!(readiness(push()), PerceptionReadiness::Transitioning);
    // It wins over loading.
    let mut loading = push();
    loading.push(seeded(5, 3, ProgressIndicator, Seed::default()));
    assert_eq!(readiness(loading), PerceptionReadiness::Transitioning);
}

#[test]
fn a_peeking_carousel_or_a_background_layer_is_not_a_transition() {
    use PerceptionRole::*;
    let card = |index, x, width, label| {
        seeded(
            index,
            1,
            Button,
            Seed {
                x: Some(x),
                y: Some(300.0),
                width: Some(width),
                ..labelled(label)
            },
        )
    };
    let header = |index, label| {
        seeded(
            index,
            0,
            Text,
            Seed {
                y: Some(100.0),
                ..labelled(label)
            },
        )
    };
    assert_eq!(
        readiness(vec![
            seeded(1, 0, ScrollView, Seed::default()),
            card(2, -40.0, 120.0, "Previous card"),
            card(3, 90.0, 220.0, "Current card"),
            header(4, "Header"),
        ]),
        PerceptionReadiness::Ready
    );
    let background = Seed {
        x: Some(-10.0),
        y: Some(0.0),
        width: Some(420.0),
        height: Some(800.0),
        ..Seed::default()
    };
    assert_eq!(
        readiness(vec![seeded(1, 0, Image, background), header(2, "Welcome")]),
        PerceptionReadiness::Ready
    );
}

// Heading and check flags: identity, fingerprint, encoding and projection.

#[derive(Clone, Copy, Default)]
struct Flags {
    heading: Option<bool>,
    checkable: Option<bool>,
    checked: Option<bool>,
}

fn flags(heading: Option<bool>, checkable: Option<bool>, checked: Option<bool>) -> Flags {
    Flags {
        heading,
        checkable,
        checked,
    }
}

fn flagged(title: Flags, toggle: Flags) -> PerceptionSnapshot {
    let application = node(
        0,
        None,
        PerceptionRole::Application,
        "Application",
        rect(0.0, 0.0, 100.0, 200.0),
    );
    let mut text = node(
        1,
        Some(0),
        PerceptionRole::Text,
        "android.widget.TextView",
        rect(10.0, 20.0, 80.0, 30.0),
    );
    text.label = Some("Settings".into());
    let mut switch = node(
        2,
        Some(0),
        PerceptionRole::Switch,
        "android.widget.Switch",
        rect(10.0, 60.0, 80.0, 30.0),
    );
    switch.accessibility_identifier = Some("wifi".into());
    switch.label = Some("Wi-Fi".into());
    for (built, flags) in [(&mut text, title), (&mut switch, toggle)] {
        built.heading = flags.heading;
        built.checkable = flags.checkable;
        built.checked = flags.checked;
    }
    build(
        "app.trail.fixture",
        geometry(100.0, 200.0, 2.0),
        vec![application, text, switch],
    )
}

#[test]
fn flags_never_change_stable_ids_and_only_the_check_state_moves_the_fingerprint() {
    let unobserved = flagged(Flags::default(), Flags::default());
    let descriptive = flagged(
        flags(Some(true), Some(false), None),
        flags(Some(false), Some(true), None),
    );
    let observed_off = flagged(
        flags(Some(false), Some(false), None),
        flags(Some(false), Some(true), Some(false)),
    );
    let observed_on = flagged(
        flags(Some(true), Some(false), None),
        flags(Some(false), Some(true), Some(true)),
    );
    let ids = |s: &PerceptionSnapshot| {
        s.elements
            .iter()
            .map(|e| e.stable_id.clone())
            .collect::<Vec<_>>()
    };
    for other in [&descriptive, &observed_off, &observed_on] {
        assert_eq!(ids(other), ids(&unobserved));
    }
    assert_eq!(descriptive.semantic_fingerprint, unobserved.semantic_fingerprint);
    assert_ne!(observed_off.semantic_fingerprint, unobserved.semantic_fingerprint);
    assert_ne!(observed_on.semantic_fingerprint, observed_off.semantic_fingerprint);
    assert_eq!(observed_on.elements[1].heading, Some(true));
    assert_eq!(observed_on.elements[2].checked, Some(true));
    assert_eq!(observed_off.elements[2].checked, Some(false));
    assert_eq!(unobserved.elements[1].heading, None);
}

#[test]
fn a_check_state_without_a_checkable_node_is_not_an_observation() {
    let snapshot = flagged(
        flags(Some(true), Some(false), Some(false)),
        flags(None, None, Some(true)),
    );
    assert_eq!(snapshot.elements[1].checked, None);
    assert_eq!(snapshot.elements[2].checked, None);
}

#[test]
fn json_omits_unobserved_flags_and_keeps_an_observed_false() {
    let unobserved = flagged(Flags::default(), Flags::default());
    let observed = flagged(
        flags(Some(true), Some(false), None),
        flags(Some(false), Some(true), Some(false)),
    );
    let json = |e: &PerceptionElement| serde_json::to_value(e).unwrap();
    let plain = json(&unobserved.elements[1]);
    assert!(plain.get("heading").is_none());
    assert!(plain.get("checkable").is_none());
    assert!(plain.get("checked").is_none());

    let title = json(&observed.elements[1]);
    assert_eq!(title["heading"], true);
    assert_eq!(title["checkable"], false);
    assert!(title.get("checked").is_none());
    let toggle = json(&observed.elements[2]);
    assert_eq!(toggle["heading"], false);
    assert_eq!(toggle["checked"], false);
}

#[test]
fn the_agent_projection_keeps_only_positive_flags_and_the_check_state() {
    let source = flagged(
        flags(Some(true), Some(false), None),
        flags(Some(false), Some(true), Some(false)),
    );
    let projected = AgentPerceptionProjector::default().project(&source);
    let find = |label: &str| {
        projected
            .elements
            .iter()
            .find(|e| e.label.as_deref() == Some(label))
            .unwrap()
    };
    let (title, toggle) = (find("Settings"), find("Wi-Fi"));
    assert_eq!(title.heading, Some(true));
    assert_eq!(title.checkable, None);
    assert_eq!(toggle.heading, None);
    assert_eq!(toggle.checkable, Some(true));
    assert_eq!(toggle.checked, Some(false));
    assert_eq!(projected.semantic_fingerprint, source.semantic_fingerprint);
}

// An activation point that is not a point of the element.

fn with_field_activation(activation: ScreenPoint) -> PerceptionSnapshot {
    let make = |index, parent, role, platform_role, identifier: &str, frame: ScreenRect| {
        let mut built = node(index, parent, role, platform_role, frame);
        built.accessibility_identifier = (!identifier.is_empty()).then(|| identifier.to_owned());
        built
    };
    let full = rect(0.0, 0.0, 390.0, 844.0);
    use PerceptionRole::*;
    let mut field = make(
        5,
        Some(4),
        TextField,
        "AXTextField",
        "details.name",
        rect(16.0, 231.0, 357.0, 47.0),
    );
    field.activation_point_in_screen_points = Some(activation);
    build(
        "com.example.app",
        geometry(390.0, 844.0, 3.0),
        vec![
            make(0, None, Application, "AXApplication", "", full),
            make(1, Some(0), Other, "AXGroup", "", full),
            // The title bar group and its back button, listed before the content.
            make(2, Some(1), Other, "AXGroup", "Details", rect(0.0, 47.0, 390.0, 54.0)),
            make(3, Some(2), Button, "AXButton", "BackButton", rect(16.0, 47.0, 44.0, 44.0)),
            make(4, Some(1), Other, "AXGroup", "details.screen", full),
            field,
        ],
    )
}

fn resolves(snapshot: &PerceptionSnapshot) -> bool {
    let query = ElementQuery::new(ElementQueryFields {
        accessibility_identifier: Some("details.name".into()),
        ..ElementQueryFields::default()
    })
    .unwrap();
    ElementQueryResolver::resolve(&query, snapshot).is_ok()
}

fn activation_of_field(snapshot: &PerceptionSnapshot) -> Option<ScreenPoint> {
    snapshot.elements[5].activation_point_in_screen_points
}

#[test]
fn an_activation_point_outside_the_frame_becomes_the_frame_center() {
    let snapshot = with_field_activation(ScreenPoint::new(0.0, 0.0).unwrap());
    assert_eq!(
        activation_of_field(&snapshot),
        Some(ScreenPoint::new(16.0 + 357.0 / 2.0, 231.0 + 47.0 / 2.0).unwrap())
    );
    assert!(resolves(&snapshot));
}

#[test]
fn an_activation_point_inside_the_frame_is_kept() {
    let point = ScreenPoint::new(40.0, 250.0).unwrap();
    let snapshot = with_field_activation(point);
    assert_eq!(activation_of_field(&snapshot), Some(point));
    assert!(resolves(&snapshot));
}
