//! A device topic made of several state topics: its value is one object with each part's latest
//! value, sent once every part has one.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode};
use trail_stream::ObservationTopicClass;

use super::{
    ObservationEmitter, ObservationFeed, ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope,
};
use crate::locking::locked;
use crate::wire::ObservationFailure;

impl ObservationTopicRegistry {
    pub fn composite_device_topic(
        name: &str,
        parts: Vec<(String, ObservationTopicDescriptor)>,
    ) -> ObservationTopicDescriptor {
        let topic = name.to_owned();
        let parts = Arc::new(parts);
        ObservationTopicDescriptor {
            name: name.to_owned(),
            topic_class: ObservationTopicClass::State,
            scope: ObservationTopicScope::Device,
            make_feed: Arc::new(move |key, client| {
                let topic = topic.clone();
                let parts = parts.clone();
                Box::pin(async move {
                    if key.device_id.is_none() {
                        return Err(ObservationFailure::Trail(
                            TrailError::new(
                                TrailErrorCode::InvalidArgument,
                                format!("The {topic} topic needs a device."),
                            )
                            .detail("field", "deviceId"),
                        ));
                    }
                    let mut feeds: Vec<(String, Arc<dyn ObservationFeed>)> = Vec::new();
                    for (part, descriptor) in parts.iter() {
                        feeds.push((part.clone(), (descriptor.make_feed)(key.clone(), client.clone()).await?));
                    }
                    Ok(Arc::new(CompositeStateObservationFeed { parts: feeds }) as Arc<dyn ObservationFeed>)
                })
            }),
        }
    }
}

/// Runs every part; the first part to end ends the topic.
pub struct CompositeStateObservationFeed {
    pub parts: Vec<(String, Arc<dyn ObservationFeed>)>,
}

#[async_trait]
impl ObservationFeed for CompositeStateObservationFeed {
    async fn run(&self, emit: ObservationEmitter) -> Result<(), ObservationFailure> {
        let latest =
            Arc::new(CompositeObservationParts::new(self.parts.iter().map(|(name, _)| name.clone()).collect()));
        let mut running = Vec::new();
        for (name, feed) in &self.parts {
            let latest = latest.clone();
            let emit = emit.clone();
            let name = name.clone();
            let part_emit = ObservationEmitter::new(move |body| {
                let composite = latest.record(body, &name);
                let emit = emit.clone();
                Box::pin(async move {
                    if let Some(composite) = composite {
                        emit.emit(composite).await;
                    }
                })
            });
            running.push(Box::pin(async move { feed.run(part_emit).await }));
        }
        if running.is_empty() {
            return Ok(());
        }
        let (first, _, _) = futures_util::future::select_all(running).await;
        first
    }
}

/// The latest value of each part, by name.
pub struct CompositeObservationParts {
    names: Vec<String>,
    latest: Mutex<BTreeMap<String, Vec<u8>>>,
}

impl CompositeObservationParts {
    pub fn new(mut names: Vec<String>) -> Self {
        names.sort();
        Self { names, latest: Mutex::new(BTreeMap::new()) }
    }

    /// The composite once every part has a value: `{"<part>":<value>,...}` in name order.
    pub fn record(&self, body: Vec<u8>, name: &str) -> Option<Vec<u8>> {
        let mut latest = locked(&self.latest);
        latest.insert(name.to_owned(), body);
        if latest.len() != self.names.len() {
            return None;
        }
        let mut composite = b"{".to_vec();
        for (index, part) in self.names.iter().enumerate() {
            if index > 0 {
                composite.push(b',');
            }
            composite.extend_from_slice(format!("\"{part}\":").as_bytes());
            composite.extend_from_slice(latest.get(part).map_or(b"null".as_slice(), Vec::as_slice));
        }
        composite.push(b'}');
        Some(composite)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn emits_the_whole_object_keys_sorted_once_every_part_has_a_value_then_on_each_change() {
        let parts = CompositeObservationParts::new(vec!["protectedScreen".into(), "biometricPrompt".into()]);
        assert_eq!(parts.record(br#"{"state":"available"}"#.to_vec(), "protectedScreen"), None);
        let first = parts.record(br#"{"a":1}"#.to_vec(), "biometricPrompt").unwrap();
        assert_eq!(
            String::from_utf8(first).unwrap(),
            r#"{"biometricPrompt":{"a":1},"protectedScreen":{"state":"available"}}"#
        );
        let second = parts.record(br#"{"a":2}"#.to_vec(), "biometricPrompt").unwrap();
        let object: serde_json::Map<String, serde_json::Value> = serde_json::from_slice(&second).unwrap();
        assert_eq!(object["biometricPrompt"]["a"], 2);
        assert_eq!(
            object.keys().cloned().collect::<Vec<_>>(),
            vec!["biometricPrompt".to_owned(), "protectedScreen".to_owned()]
        );
    }
}
