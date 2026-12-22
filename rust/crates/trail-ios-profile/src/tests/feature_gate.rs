use std::sync::Arc;

use trail_base::TrailErrorCode;
use trail_device::{
    SimulatorAction, SimulatorAppFeatureEvidence, SimulatorFeatureNoticeOrigin, SimulatorFeatureRequirementMap,
    SimulatorProfileConfig, SimulatorProfileDeviceConfig, StaticSimulatorProfileConfiguration,
};

use super::support::*;
use crate::{SimulatorFeatureCatalog, SimulatorFeatureGate};

fn gate(config: SimulatorProfileConfig) -> SimulatorFeatureGate {
    SimulatorFeatureGate::new(Arc::new(StaticSimulatorProfileConfiguration::new(config)))
}

fn evidence(id: &str, evidence: &str) -> SimulatorAppFeatureEvidence {
    SimulatorAppFeatureEvidence { feature: feature(id), evidence: evidence.to_owned() }
}

#[tokio::test]
async fn with_slim_off_no_action_is_refused() {
    let gate = gate(config(false, &[]));

    assert!(gate.missing_features(&SimulatorAction::add_media(), "SIM-A").await.is_empty());
    gate.require_features(&SimulatorAction::add_media(), "SIM-A").await.unwrap();
}

#[tokio::test]
async fn an_action_whose_feature_is_on_runs() {
    let gate = gate(config(true, &["photos-library"]));

    gate.require_features(&SimulatorAction::add_media(), "SIM-A").await.unwrap();
}

#[tokio::test]
async fn an_action_whose_feature_is_off_says_which_and_how_to_fix_it() {
    let gate = gate(config(true, &[]));

    let error = gate.require_features(&SimulatorAction::permission("siri"), "SIM-A").await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::SimulatorFeatureDisabled);
    assert_eq!(error.detail_value("feature"), Some("siri-intelligence"));
    assert_eq!(error.detail_value("action"), Some("permission:siri"));
    assert_eq!(
        error.detail_value("remediation"),
        Some("trail simulator services enable siri-intelligence --device SIM-A")
    );
    assert!(error.detail_value("labels").unwrap().contains("siriknowledged"));
}

#[tokio::test]
async fn a_slim_device_refuses_app_facing_actions() {
    let gate = gate(config(true, &[]));

    assert_eq!(
        gate.missing_features(&SimulatorAction::add_media(), "SIM-A").await,
        vec![feature("photos-library")]
    );
    assert_eq!(
        gate.missing_features(&SimulatorAction::open_universal_link(), "SIM-A").await,
        vec![feature("universal-links")]
    );
}

#[tokio::test]
async fn a_feature_turned_on_for_this_device_stops_the_refusal() {
    let mut config = config(true, &[]);
    config.devices.insert(
        "SIM-A".to_owned(),
        SimulatorProfileDeviceConfig { enabled_features: features(&["photos-library"]), ..Default::default() },
    );
    let gate = gate(config);

    gate.require_features(&SimulatorAction::add_media(), "SIM-A").await.unwrap();
    assert_eq!(
        gate.missing_features(&SimulatorAction::add_media(), "SIM-B").await,
        vec![feature("photos-library")]
    );
}

#[tokio::test]
async fn an_action_with_no_requirement_is_never_gated() {
    let gate = gate(config(true, &[]));

    gate.require_features(&SimulatorAction::new("take-screenshot"), "SIM-A").await.unwrap();
}

#[tokio::test]
async fn a_refusal_leaves_an_offer_behind() {
    let configuration = InMemoryProfileConfiguration::new(config(true, &[]));
    let gate = SimulatorFeatureGate::new(configuration.clone());

    assert!(gate.require_features(&SimulatorAction::permission("siri"), "SIM-A").await.is_err());

    let raised = configuration.raised("SIM-A");
    assert_eq!(raised.len(), 1);
    assert_eq!(raised[0].feature, feature("siri-intelligence"));
    assert_eq!(raised[0].origin, SimulatorFeatureNoticeOrigin::Action { name: "permission:siri".to_owned() });
}

#[tokio::test]
async fn what_an_app_declares_becomes_offers_for_features_that_are_off() {
    let configuration = InMemoryProfileConfiguration::new(config(true, &["push"]));
    let gate = SimulatorFeatureGate::new(configuration.clone());

    let raised = gate
        .raise_application_notices(
            &[
                evidence("widgets-live-activities", "NSSupportsLiveActivities"),
                evidence("push", "aps-environment"),
            ],
            "com.example.app",
            "SIM-A",
        )
        .await;

    assert_eq!(raised, vec![feature("widgets-live-activities")]);
    assert_eq!(
        configuration.raised("SIM-A")[0].origin,
        SimulatorFeatureNoticeOrigin::Application {
            bundle_id: "com.example.app".to_owned(),
            evidence: "NSSupportsLiveActivities".to_owned()
        }
    );
}

#[tokio::test]
async fn an_app_on_a_stock_simulator_raises_nothing() {
    let configuration = InMemoryProfileConfiguration::new(config(false, &[]));
    let gate = SimulatorFeatureGate::new(configuration.clone());

    let raised = gate
        .raise_application_notices(
            &[evidence("widgets-live-activities", "NSSupportsLiveActivities")],
            "com.example.app",
            "SIM-A",
        )
        .await;

    assert!(raised.is_empty());
    assert!(configuration.raised("SIM-A").is_empty());
}

#[test]
fn the_requirement_map_says_what_an_action_needs() {
    let map = SimulatorFeatureRequirementMap::standard();

    assert_eq!(map.features(&SimulatorAction::open_universal_link()), [feature("universal-links")]);
    assert_eq!(map.features(&SimulatorAction::permission("photos")), [feature("photos-library")]);
    assert!(map.features(&SimulatorAction::new("nothing-like-this")).is_empty());
}

#[test]
fn every_feature_the_map_names_is_in_the_catalog() {
    let catalog = SimulatorFeatureCatalog::bundled().unwrap();
    let map = SimulatorFeatureRequirementMap::standard();

    for action in map.actions() {
        for required in map.features(&action) {
            assert!(catalog.feature(required).is_some(), "{action} names {required}");
        }
    }
}
