//! The `devicePairings` topic as the daemon offers it.

use crate::support;

#[tokio::test]
async fn device_pairings_is_a_global_state_topic() {
    let home = tempfile::tempdir().unwrap();
    let composition =
        support::bare_composition("pairing-topic", home.path(), trail_base::ContinuousRuntimeClock::shared()).await;
    let descriptor = composition.observation_channel.registry.descriptor("devicePairings").expect("registered");
    assert_eq!(descriptor.name, "devicePairings");
    assert_eq!(descriptor.topic_class.as_str(), "state");
    assert_eq!(descriptor.scope.as_str(), "global");
}
