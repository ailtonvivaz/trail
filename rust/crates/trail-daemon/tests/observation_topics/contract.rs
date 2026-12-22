//! The registry against the contract's list of topics.

use std::collections::BTreeMap;
use std::path::PathBuf;

use trail_daemon::observations::ObservationTopicRegistry;
use yaml_rust2::{Yaml, YamlLoader};

use crate::support::Daemon;

fn contract_topics() -> BTreeMap<String, (String, String)> {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../Contracts/websocket.yaml");
    let documents = YamlLoader::load_from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let topics = documents[0]["x-trail-topics"].as_vec().expect("the contract lists the topics");
    let text = |topic: &Yaml, field: &str| topic[field].as_str().unwrap().to_owned();
    let listed: BTreeMap<_, _> =
        topics.iter().map(|topic| (text(topic, "name"), (text(topic, "class"), text(topic, "scope")))).collect();
    assert_eq!(listed.len(), topics.len(), "the contract lists a topic twice");
    listed
}

fn registered_topics(registry: &ObservationTopicRegistry) -> BTreeMap<String, (String, String)> {
    let topics = registry.all();
    let registered: BTreeMap<_, _> = topics
        .iter()
        .map(|topic| (topic.name.clone(), (topic.topic_class.as_str().to_owned(), topic.scope.as_str().to_owned())))
        .collect();
    assert_eq!(registered.len(), topics.len(), "the registry has a topic twice");
    registered
}

#[tokio::test]
async fn every_registered_topic_is_the_contracts_with_its_class_and_scope() {
    let contract = contract_topics();
    for (name, registered) in registered_topics(&Daemon::new().registry) {
        assert_eq!(Some(&registered), contract.get(&name), "{name}");
    }
}

/// `simulatorServices` exists for an iOS device alone, so the iOS provider serves it.
#[tokio::test]
async fn the_registry_and_the_contract_are_one_set_of_topics() {
    let mut contract = contract_topics();
    assert!(contract.remove("simulatorServices").is_some());
    assert_eq!(registered_topics(&Daemon::new().registry), contract);
}

#[tokio::test]
async fn the_network_condition_and_location_topics_are_registered_as_state_with_their_scope() {
    let registered = registered_topics(&Daemon::new().registry);
    for (name, scope) in [
        ("networkCondition", "device"),
        ("hostCameras", "device"),
        ("screenGeometry", "device"),
        ("location", "device"),
        ("locationPlaces", "global"),
        ("locationTripPath", "device"),
        ("deepLinks", "global"),
        ("appDataSources", "device"),
        ("appDataContent", "device"),
        ("appDataTable", "device"),
    ] {
        assert_eq!(registered.get(name), Some(&("state".to_owned(), scope.to_owned())), "{name}");
    }
}
