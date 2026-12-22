//! Identity across captures, and resolving targets and queries against a snapshot.

mod support;

use support::*;
use trail_base::TrailErrorCode;
use trail_runtime::*;

const APP: &str = "app.trail.fixture";

struct Fixture {
    id: &'static str,
    mutation: u64,
    primary_label: &'static str,
    secondary_label: &'static str,
    primary_enabled: bool,
    primary_width: f64,
    frame_offset: f64,
}

impl Default for Fixture {
    fn default() -> Self {
        Self {
            id: "snapshot",
            mutation: 0,
            primary_label: "Continue",
            secondary_label: "Secondary",
            primary_enabled: true,
            primary_width: 40.0,
            frame_offset: 0.0,
        }
    }
}

impl Fixture {
    fn build(self) -> PerceptionSnapshot {
        let application = node(
            0,
            None,
            PerceptionRole::Application,
            "Application",
            rect(0.0, 0.0, 100.0, 200.0),
        );
        let mut primary = node(
            1,
            Some(0),
            PerceptionRole::Button,
            "Button",
            rect(10.0 + self.frame_offset, 20.0, self.primary_width, 30.0),
        );
        primary.accessibility_identifier = Some("primary".into());
        primary.label = Some(self.primary_label.into());
        primary.enabled = self.primary_enabled;
        let mut secondary = node(
            2,
            Some(0),
            PerceptionRole::Button,
            "Button",
            rect(10.0, 60.0, 40.0, 30.0),
        );
        secondary.label = Some(self.secondary_label.into());
        let observation = PlatformPerceptionObservation::new(
            APP,
            geometry(100.0, 200.0, 2.0),
            vec![application, primary, secondary],
        );
        let request = PerceptionRequest::new(APP).unwrap();
        PerceptionSnapshotBuilder::build(observation, &request, provenance(self.id, self.mutation))
            .unwrap()
    }
}

fn target(selectors: ElementTargetSelectors) -> ElementTarget {
    ElementTarget::new(selectors).unwrap()
}

fn query(fields: ElementQueryFields) -> ElementQuery {
    ElementQuery::new(fields).unwrap()
}

fn by_value(value: &str) -> ElementQuery {
    query(ElementQueryFields {
        value: Some(value.into()),
        ..ElementQueryFields::default()
    })
}

fn by_identifier(identifier: &str) -> ElementQuery {
    query(ElementQueryFields {
        accessibility_identifier: Some(identifier.into()),
        ..ElementQueryFields::default()
    })
}

fn buttons(index: Option<i64>) -> ElementQuery {
    query(ElementQueryFields {
        role: Some(PerceptionRole::Button),
        index,
        ..ElementQueryFields::default()
    })
}

#[test]
fn stable_ids_and_fingerprints_ignore_capture_metadata() {
    let first = Fixture {
        id: "snapshot-a",
        mutation: 1,
        ..Fixture::default()
    }
    .build();
    let second = Fixture {
        id: "snapshot-b",
        mutation: 9,
        ..Fixture::default()
    }
    .build();
    let ids = |s: &PerceptionSnapshot| {
        s.elements
            .iter()
            .map(|e| e.stable_id.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(ids(&first), ids(&second));
    assert_eq!(first.semantic_fingerprint, second.semantic_fingerprint);
    assert_ne!(first.reference().snapshot_id, second.reference().snapshot_id);
    assert_ne!(
        first.reference().mutation_sequence,
        second.reference().mutation_sequence
    );
}

#[test]
fn subpixel_frame_noise_is_quantized_but_state_changes_the_fingerprint() {
    let offset = |frame_offset| {
        Fixture {
            frame_offset,
            ..Fixture::default()
        }
        .build()
        .semantic_fingerprint
    };
    let baseline = offset(0.0);
    assert_eq!(baseline, offset(0.1));
    assert_ne!(baseline, offset(1.0));
    let relabelled = Fixture {
        primary_label: "Continue now",
        ..Fixture::default()
    }
    .build();
    assert_ne!(baseline, relabelled.semantic_fingerprint);
}

#[test]
fn the_resolver_uses_stable_identity_and_creates_a_narrow_native_target() {
    let stable_id = Fixture::default().build().elements[1].stable_id.clone();
    let current = Fixture {
        primary_label: "Localized",
        frame_offset: 20.0,
        ..Fixture::default()
    }
    .build();
    let grounded = ElementTargetResolver::resolve(
        &target(ElementTargetSelectors {
            stable_id: Some(stable_id.clone()),
            ..ElementTargetSelectors::default()
        }),
        &current,
    )
    .unwrap();
    assert_eq!(grounded.element.stable_id, stable_id);
    assert_eq!(grounded.element.label.as_deref(), Some("Localized"));
    assert_eq!(
        grounded.native_target.accessibility_identifier.as_deref(),
        Some("primary")
    );
    assert_eq!(grounded.native_target.stable_id, None);
}

#[test]
fn the_resolver_refuses_absent_ambiguous_disabled_and_degenerate_targets() {
    let identifier = || {
        target(ElementTargetSelectors {
            accessibility_identifier: Some("primary".into()),
            ..ElementTargetSelectors::default()
        })
    };
    let code = |t: &ElementTarget, s: &PerceptionSnapshot| {
        ElementTargetResolver::resolve(t, s).unwrap_err().code
    };
    let snapshot = Fixture::default().build();
    let missing = target(ElementTargetSelectors {
        label: Some("Missing".into()),
        ..ElementTargetSelectors::default()
    });
    assert!(ElementTargetResolver::resolve(&missing, &snapshot).is_err());
    let role = target(ElementTargetSelectors {
        role: Some(PerceptionRole::Button),
        ..ElementTargetSelectors::default()
    });
    assert_eq!(code(&role, &snapshot), TrailErrorCode::TargetAmbiguous);
    let disabled = Fixture {
        primary_enabled: false,
        ..Fixture::default()
    }
    .build();
    assert_eq!(
        code(&identifier(), &disabled),
        TrailErrorCode::TargetNotActionable
    );
    let degenerate = Fixture {
        primary_width: 0.0,
        ..Fixture::default()
    }
    .build();
    assert_eq!(
        code(&identifier(), &degenerate),
        TrailErrorCode::TargetNotActionable
    );
}

#[test]
fn a_query_prioritizes_the_exact_accessibility_id_over_visible_text() {
    let snapshot = Fixture {
        secondary_label: "primary",
        ..Fixture::default()
    }
    .build();
    let resolved = ElementQueryResolver::resolve(&by_value("primary"), &snapshot).unwrap();
    assert_eq!(
        resolved.element.accessibility_identifier.as_deref(),
        Some("primary")
    );
    assert_eq!(resolved.element.index, 1);
}

#[test]
fn a_query_supports_exact_text_role_index_and_typed_refusal() {
    let snapshot = Fixture::default().build();
    let resolve = |q: ElementQuery| ElementQueryResolver::resolve(&q, &snapshot);
    assert_eq!(resolve(by_value("Continue")).unwrap().element.index, 1);
    assert_eq!(
        resolve(buttons(None)).unwrap_err().code,
        TrailErrorCode::TargetAmbiguous
    );
    assert_eq!(resolve(buttons(Some(1))).unwrap().element.index, 2);
    assert_eq!(
        resolve(by_value("Missing")).unwrap_err().code,
        TrailErrorCode::TargetNotFound
    );
    let disabled = Fixture {
        primary_enabled: false,
        ..Fixture::default()
    }
    .build();
    assert_eq!(
        ElementQueryResolver::resolve(&by_identifier("primary"), &disabled)
            .unwrap_err()
            .code,
        TrailErrorCode::TargetNotActionable
    );
}
