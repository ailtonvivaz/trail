//! The agent projection of a canonical snapshot.

mod support;

use std::collections::HashSet;

use support::*;
use trail_runtime::*;

const APP: &str = "app.vivaz.sample";

#[derive(Default)]
struct Spec {
    label: Option<String>,
    identifier: Option<String>,
    x: Option<f64>,
    y: Option<f64>,
    scrollable: Option<bool>,
}

fn full(index: usize, parent: Option<usize>, role: PerceptionRole, spec: Spec) -> PlatformPerceptionNode {
    let frame = rect(
        spec.x.unwrap_or((index % 20) as f64),
        spec.y.unwrap_or((index % 40) as f64),
        100.0,
        40.0,
    );
    let mut built = node(index, parent, role, role.as_str(), frame);
    built.accessibility_identifier = spec
        .identifier
        .or_else(|| (role == PerceptionRole::Button).then(|| format!("button-{index}")));
    built.label = spec.label;
    built.scrollable = spec.scrollable;
    built
}

fn spec(label: impl Into<String>) -> Spec {
    Spec {
        label: Some(label.into()),
        ..Spec::default()
    }
}

fn at(label: impl Into<String>, y: f64) -> Spec {
    Spec {
        y: Some(y),
        ..spec(label)
    }
}

fn point(label: impl Into<String>, x: f64, y: f64) -> Spec {
    Spec {
        x: Some(x),
        ..at(label, y)
    }
}

fn bare(y: Option<f64>) -> Spec {
    Spec {
        y,
        ..Spec::default()
    }
}

fn root() -> PlatformPerceptionNode {
    full(0, None, PerceptionRole::Application, Spec::default())
}

fn observation(nodes: Vec<PlatformPerceptionNode>) -> PlatformPerceptionObservation {
    PlatformPerceptionObservation::new(APP, geometry(393.0, 852.0, 3.0), nodes)
}

fn snapshot(nodes: Vec<PlatformPerceptionNode>) -> PerceptionSnapshot {
    build_observation(observation(nodes))
}

fn project(source: &PerceptionSnapshot) -> PerceptionSnapshot {
    AgentPerceptionProjector::default().project(source)
}

fn budgeted(elements: usize, bytes: usize, text: usize, source: &PerceptionSnapshot) -> PerceptionSnapshot {
    AgentPerceptionProjector::new(AgentPerceptionBudget::new(elements, bytes, text), HashSet::new())
        .project(source)
}

fn layered(layer: PerceptionLayer, source: &PerceptionSnapshot) -> PerceptionSnapshot {
    AgentPerceptionProjector::new(AgentPerceptionBudget::default(), HashSet::from([layer]))
        .project(source)
}

fn labels(snapshot: &PerceptionSnapshot) -> Vec<&str> {
    snapshot
        .elements
        .iter()
        .filter_map(|e| e.label.as_deref())
        .collect()
}

fn element<'a>(snapshot: &'a PerceptionSnapshot, label: &str) -> &'a PerceptionElement {
    snapshot
        .elements
        .iter()
        .find(|e| e.label.as_deref() == Some(label))
        .unwrap()
}

use PerceptionRole::{Application, Button, Key, Keyboard, Other, ScrollView, Text, TextField, Window};

#[test]
fn removes_scaffolding_and_preserves_stable_targets_without_calling_it_truncation() {
    let source = snapshot(vec![
        root(),
        full(1, Some(0), Button, spec("Continue")),
        full(2, Some(0), Text, spec("Welcome")),
        full(3, Some(0), Text, Spec::default()),
    ]);
    let result = project(&source);
    let roles: Vec<_> = result.elements.iter().map(|e| e.role).collect();
    assert_eq!(roles, [Button, Text]);
    let ids: Vec<_> = result.elements.iter().map(|e| e.element_id.as_str()).collect();
    assert_eq!(ids, ["node-0", "node-1"]);
    let indices: Vec<_> = result.elements.iter().map(|e| e.index).collect();
    assert_eq!(indices, [0, 1]);
    assert!(result.elements.iter().all(|e| e.parent_element_id.is_none()));
    assert_eq!(result.elements[0].stable_id, source.elements[1].stable_id);
    // Filtering scaffolding on purpose is not a cut: the screen is complete.
    assert!(!result.truncated);
    assert_eq!(result.quality, PerceptionQuality::Complete);
    assert_eq!(result.omitted_element_count, 0);
    assert_eq!(result.truncation_reason, None);
    assert!(result.offscreen.is_none());
}

#[test]
fn element_budget_cuts_are_truncation_with_their_reason_and_count() {
    let mut nodes = vec![root()];
    for index in 1..=10 {
        nodes.push(full(index, Some(0), Button, at(format!("B{index}"), (index * 50) as f64)));
    }
    let result = budgeted(4, 64 * 1_024, 80, &snapshot(nodes));
    assert_eq!(result.elements.len(), 4);
    assert!(result.truncated);
    assert_eq!(result.quality, PerceptionQuality::Truncated);
    assert_eq!(result.truncation_reason.as_deref(), Some("element_budget"));
    assert_eq!(result.omitted_element_count, 6);
}

#[test]
fn over_budget_the_controls_go_in_before_a_long_run_of_cells_and_order_stays() {
    // A large grid: many cells come before the footer's Continue button.
    let control = |index, label: &str, identifier: String, role, y| {
        full(
            index,
            Some(0),
            role,
            Spec {
                identifier: Some(identifier),
                ..at(label, y)
            },
        )
    };
    let mut nodes = vec![root(), control(1, "Skip", "skip".into(), Button, 40.0)];
    for index in 2..=41 {
        nodes.push(control(
            index,
            &format!("Seat {index}"),
            format!("seat-{index}"),
            Other,
            (60 + index * 15) as f64,
        ));
    }
    nodes.push(control(42, "Continue", "continue".into(), Button, 800.0));
    let result = budgeted(10, 64 * 1_024, 80, &snapshot(nodes));
    let identifiers: Vec<_> = result
        .elements
        .iter()
        .map(|e| e.accessibility_identifier.clone().unwrap())
        .collect();
    assert_eq!(result.elements.len(), 10);
    assert_eq!(identifiers.first().unwrap(), "skip");
    assert_eq!(identifiers.last().unwrap(), "continue");
    // The cells fill what is left, from the top, in document order.
    let seats: Vec<_> = (2..=9).map(|i| format!("seat-{i}")).collect();
    assert_eq!(identifiers[1..9], seats[..]);
    let indices: Vec<_> = result.elements.iter().map(|e| e.index).collect();
    assert_eq!(indices, (0..10).collect::<Vec<_>>());
    assert_eq!(result.truncation_reason.as_deref(), Some("element_budget"));
    assert_eq!(result.omitted_element_count, 32);
}

#[test]
fn when_everything_fits_nothing_is_reordered() {
    let result = project(&snapshot(vec![
        root(),
        full(1, Some(0), Text, at("Title", 40.0)),
        full(2, Some(0), Button, at("Go", 100.0)),
        full(3, Some(0), Text, at("Footer", 200.0)),
    ]));
    assert_eq!(labels(&result), ["Title", "Go", "Footer"]);
    assert!(!result.truncated);
}

/// The agent projection as the daemon sends it: no `index`/`depth`, short identity.
fn agent_wire_form(snapshot: &PerceptionSnapshot) -> Vec<u8> {
    let mut object = serde_json::to_value(snapshot).unwrap();
    for element in object["elements"].as_array_mut().unwrap() {
        let element = element.as_object_mut().unwrap();
        element.remove("index");
        element.remove("depth");
        let short = AgentPerceptionProjector::agent_stable_id(element["stableId"].as_str().unwrap());
        element.insert("stableId".into(), short.into());
    }
    // The reference encoder escapes the solidus.
    serde_json::to_string(&object).unwrap().replace('/', "\\/").into_bytes()
}

#[test]
fn enforces_element_text_and_encoded_byte_budgets() {
    let mut nodes = vec![root()];
    for index in 1..=400 {
        let label = format!("{index}-{}", "🚀".repeat(200));
        nodes.push(full(index, Some(0), Button, spec(label)));
    }
    let result = budgeted(32, 8 * 1_024, 40, &snapshot(nodes));
    let encoded = agent_wire_form(&result);
    assert!(result.elements.len() <= 32);
    assert!(encoded.len() <= 8 * 1_024);
    // The budget is spent close to the limit, not on a loose estimate.
    assert!(encoded.len() > 8 * 1_024 - 600, "{}", encoded.len());
    assert!(
        result
            .elements
            .iter()
            .all(|e| e.label.as_ref().is_none_or(|l| l.chars().count() <= 40))
    );
    assert!(result.omitted_element_count > 0);
    assert_eq!(result.truncation_reason.as_deref(), Some("byte_budget"));
}

#[test]
fn frames_go_in_tenths_of_a_point_and_the_identity_is_cut_to_16_hex_digits() {
    let result = project(&snapshot(vec![
        root(),
        full(1, Some(0), Button, point("Go", 241.142_857_142_857_14, 100.571_428_571_428_57)),
    ]));
    let element = &result.elements[0];
    assert_eq!(element.frame_in_screen_points.x, 241.1);
    assert_eq!(element.frame_in_screen_points.y, 100.6);
    // The runtime keeps the canonical identity; the wire form carries its prefix.
    assert_eq!(element.stable_id.len(), 71);
    let short = AgentPerceptionProjector::agent_stable_id(&element.stable_id);
    assert_eq!(short.len(), 23);
    assert!(element.stable_id.starts_with(&short));
}

#[test]
fn a_source_cut_keeps_its_own_reason() {
    let mut source = observation(vec![root(), full(1, Some(0), Button, spec("Continue"))]);
    source.truncated = true;
    source.truncation_reason = Some("node_limit".into());
    let result = project(&build_observation(source));
    assert!(result.truncated);
    assert_eq!(result.truncation_reason.as_deref(), Some("source:node_limit"));
    assert_eq!(result.omitted_element_count, 0);
}

#[test]
fn long_text_is_cut_to_80_characters_with_a_mark_and_identifiers_stay_whole() {
    let long = "a".repeat(100);
    let exact = "b".repeat(80);
    let long_identifier = "i".repeat(120);
    let result = project(&snapshot(vec![
        root(),
        full(
            1,
            Some(0),
            Button,
            Spec {
                identifier: Some(long_identifier.clone()),
                ..spec(long)
            },
        ),
        full(2, Some(0), Text, at(exact.clone(), 300.0)),
    ]));
    let clipped = result.elements.iter().find(|e| e.role == Button).unwrap();
    let whole = result.elements.iter().find(|e| e.role == Text).unwrap();
    let label = clipped.label.as_deref().unwrap();
    assert_eq!(label, format!("{}…", "a".repeat(79)));
    assert_eq!(label.chars().count(), 80);
    assert_eq!(clipped.clipped_fields, Some(vec![PerceptionClippedField::Label]));
    assert_eq!(clipped.accessibility_identifier.as_ref(), Some(&long_identifier));
    assert_eq!(whole.label.as_ref(), Some(&exact));
    assert_eq!(whole.clipped_fields, None);
    assert!(!result.truncated);
    let json = serde_json::to_value(clipped).unwrap();
    assert_eq!(json["clippedFields"], serde_json::json!(["label"]));
}

#[test]
fn off_screen_content_becomes_hints_by_side_never_elements() {
    // Viewport 393 x 852. Centers: y 20 (on), y 852.3 (on, inside the half point of rounding
    // slack), y 900 (below), y -100 (above), x 500 (right).
    let result = project(&snapshot(vec![
        root(),
        full(1, Some(0), Button, at("Top", 0.0)),
        full(2, Some(0), Text, at("Edge", 832.3)),
        full(3, Some(0), Text, at("Below 1", 880.0)),
        full(4, Some(0), Text, at("Below 2", 1_000.0)),
        full(5, Some(0), Text, at("Below 1", 1_200.0)),
        full(6, Some(0), Button, bare(Some(1_300.0))),
        full(7, Some(0), Text, at("Header", -120.0)),
        full(8, Some(0), Text, point("Side", 450.0, 100.0)),
    ]));
    assert_eq!(labels(&result), ["Top", "Edge"]);
    assert!(!result.truncated);
    let hints = result.offscreen.unwrap();
    use PerceptionOffscreenSide::{Above, Below, Right};
    let sides: Vec<_> = hints.iter().map(|h| h.side).collect();
    assert_eq!(sides, [Above, Below, Right]);
    let hint = |side| hints.iter().find(|h| h.side == side).unwrap();
    assert_eq!(hint(Below).labels, ["Below 1", "Below 2"]);
    assert_eq!(hint(Below).count, 3);
    assert_eq!(hint(Above).labels, ["Header"]);
    assert_eq!(hint(Right).count, 1);
}

#[test]
fn off_screen_labels_are_capped_at_five_and_cut_like_element_text() {
    let mut nodes = vec![root()];
    for index in 1..=8 {
        let label = if index == 1 {
            "x".repeat(90)
        } else {
            format!("Row {index}")
        };
        nodes.push(full(index, Some(0), Text, at(label, 900.0 + (index * 50) as f64)));
    }
    let result = project(&snapshot(nodes));
    let below = &result.offscreen.unwrap()[0];
    assert_eq!(below.count, 8);
    assert_eq!(below.labels.len(), 5);
    assert_eq!(below.labels[0], format!("{}…", "x".repeat(79)));
}

#[test]
fn a_query_matches_the_whole_text_or_exactly_the_cut_form_the_agent_saw() {
    let long = "Ao continuar você concorda com os termos de uso e a política de privacidade do app de teste";
    let (shown, _) = AgentTextClip::clip(long, AgentTextClip::MAXIMUM_CHARACTERS);
    let shown = shown.into_owned();
    assert_eq!(shown.chars().count(), 80);
    let matches = |candidate: &str, query: &str| AgentTextClip::matches(Some(candidate), query);
    let mut shortened = shown.clone();
    shortened.pop();
    assert!(matches(long, long));
    assert!(matches(long, &shown));
    assert!(!matches(long, &shortened));
    assert!(!matches(long, "Ao continuar…"));
    assert!(!matches("Short…", "Short"));
    assert!(matches("Short…", "Short…"));
    // Decomposed input still matches its precomposed text.
    assert!(matches("você", "voce\u{0302}"));

    let source = snapshot(vec![root(), full(1, Some(0), Button, spec(long))]);
    let projected = project(&source);
    let query = ElementQuery::new(ElementQueryFields {
        value: projected.elements[0].label.clone(),
        ..ElementQueryFields::default()
    })
    .unwrap();
    let resolved = ElementQueryResolver::resolve(&query, &source).unwrap();
    assert_eq!(resolved.element.label.as_deref(), Some(long));
    assert_eq!(resolved.element.stable_id, source.elements[1].stable_id);
}

#[test]
fn system_keyboard_keys_stay_out_of_the_element_budget_and_one_flag_says_it_is_up() {
    let mut nodes = vec![
        root(),
        full(1, Some(0), TextField, at("Name", 100.0)),
        full(2, Some(0), Keyboard, bare(Some(560.0))),
    ];
    for (offset, letter) in ('a'..='z').enumerate() {
        nodes.push(full(3 + offset, Some(2), Key, at(letter.to_string(), 600.0)));
    }
    // Not a key, but inside the keyboard: the next-keyboard button goes too.
    nodes.push(full(29, Some(2), Button, at("Next keyboard", 760.0)));
    // A keypad the app draws itself is content.
    nodes.push(full(30, Some(0), Button, at("1", 300.0)));
    let result = budgeted(4, 64 * 1_024, 80, &snapshot(nodes));
    assert_eq!(labels(&result), ["Name", "1"]);
    assert_eq!(result.keyboard_visible, Some(true));
    assert!(!result.truncated, "Leaving the keyboard out is not a cut.");
    assert_eq!(result.omitted_element_count, 0);
    assert!(result.offscreen.is_none());
}

#[test]
fn the_control_row_beside_the_keyboard_goes_too_only_in_the_keyboards_window() {
    let control = |index, parent, label: &str, identifier: &str, y| {
        full(
            index,
            Some(parent),
            Button,
            Spec {
                identifier: (!identifier.is_empty()).then(|| identifier.to_owned()),
                ..at(label, y)
            },
        )
    };
    let result = project(&snapshot(vec![
        root(),
        full(1, Some(0), Window, Spec::default()),
        control(2, 1, "Dictate", "dictation", 100.0),
        // The globe's words in the app's own window are content.
        control(3, 1, "Next keyboard", "", 780.0),
        full(4, Some(0), Window, Spec::default()),
        full(5, Some(4), Other, bare(Some(560.0))),
        full(6, Some(5), Keyboard, bare(Some(560.0))),
        full(7, Some(6), Key, at("q", 600.0)),
        full(8, Some(5), Other, bare(Some(760.0))),
        // The globe has no system identifier and its label is the device's language: it joins
        // the keyboard by sitting under the keyboard's top edge in the keyboard's window.
        control(9, 8, "Próximo teclado", "", 780.0),
        control(10, 8, "Dictate", "dictation", 780.0),
        control(11, 4, "Done", "", 520.0),
    ]));
    assert_eq!(labels(&result), ["Dictate", "Next keyboard", "Done"]);
    assert_eq!(result.elements[0].frame_in_screen_points.y, 100.0);
    assert_eq!(result.keyboard_visible, Some(true));
}

#[test]
fn a_keyboard_parked_below_the_viewport_is_not_up_and_leaves_no_hint() {
    let result = project(&snapshot(vec![
        root(),
        full(1, Some(0), Button, at("Done", 100.0)),
        full(2, Some(0), Keyboard, bare(Some(900.0))),
        full(3, Some(2), Key, at("q", 920.0)),
    ]));
    assert_eq!(labels(&result), ["Done"]);
    assert_eq!(result.keyboard_visible, Some(false));
    assert!(result.offscreen.is_none());
}

#[test]
fn with_no_keyboard_in_the_tree_the_platforms_word_stands() {
    for platform in [Some(true), Some(false), None] {
        let mut source = observation(vec![root(), full(1, Some(0), Button, at("Done", 100.0))]);
        source.keyboard_visible = platform;
        assert_eq!(project(&build_observation(source)).keyboard_visible, platform);
    }
}

#[test]
fn the_offscreen_layer_keeps_past_the_screen_elements_with_their_side() {
    let source = snapshot(vec![
        root(),
        full(1, Some(0), Button, at("Top", 0.0)),
        full(2, Some(0), Text, at("Below", 1_000.0)),
        full(3, Some(0), Text, point("Side", 450.0, 100.0)),
    ]);
    let lean = project(&source);
    assert_eq!(labels(&lean), ["Top"]);
    assert!(lean.elements.iter().all(|e| e.offscreen.is_none()));

    let kept = layered(PerceptionLayer::Offscreen, &source);
    assert_eq!(labels(&kept), ["Top", "Below", "Side"]);
    let sides: Vec<_> = kept.elements.iter().map(|e| e.offscreen).collect();
    use PerceptionOffscreenSide as Side;
    assert_eq!(sides, [None, Some(Side::Below), Some(Side::Right)]);
    assert!(kept.offscreen.is_none(), "Kept as elements, not repeated as hints.");
}

#[test]
fn a_control_under_the_keyboard_says_so_and_the_keyboard_layer_brings_the_keys_back() {
    let source = snapshot(vec![
        root(),
        full(1, Some(0), TextField, point("Under", 1.0, 600.0)),
        full(2, Some(0), Button, point("Clear", 1.0, 100.0)),
        full(
            3,
            Some(0),
            Keyboard,
            Spec {
                x: Some(0.0),
                ..bare(Some(560.0))
            },
        ),
        full(4, Some(3), Key, point("q", 0.0, 600.0)),
        full(5, Some(3), Key, point("w", 0.0, 620.0)),
    ]);
    let lean = project(&source);
    assert_eq!(labels(&lean), ["Under", "Clear"]);
    assert_eq!(element(&lean, "Under").covered_by.as_deref(), Some("keyboard"));
    assert_eq!(element(&lean, "Clear").covered_by, None);

    let with_keys = layered(PerceptionLayer::Keyboard, &source);
    assert_eq!(labels(&with_keys), ["Under", "Clear", "q", "w"]);
    // A key is never covered by the keyboard it belongs to.
    assert!(
        with_keys
            .elements
            .iter()
            .filter(|e| e.role == Key)
            .all(|e| e.covered_by.is_none())
    );
}

#[test]
fn unlabeled_scrollable_containers_stay_in_the_agent_snapshot() {
    let result = project(&snapshot(vec![
        root(),
        full(
            1,
            Some(0),
            ScrollView,
            Spec {
                scrollable: Some(true),
                ..Spec::default()
            },
        ),
        full(2, Some(1), Button, at("Continue", 100.0)),
        full(3, Some(0), Other, Spec::default()),
    ]));
    let roles: Vec<_> = result.elements.iter().map(|e| e.role).collect();
    assert_eq!(roles, [ScrollView, Button]);
    assert_eq!(result.elements[0].scrollable, Some(true));
    let _ = Application;
}
