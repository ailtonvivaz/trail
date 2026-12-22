//! What the per-device topics share: who the daemon reads a device as and how a key is checked.

use std::collections::BTreeSet;
use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use futures_util::StreamExt;
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::{DaemonApplication, OBSERVER_CLIENT_INSTANCE_ID};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_stream::PollingObservationSource;

use super::state_topic;
use crate::observations::{
    ObservationKey, ObservationReading, ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope,
    ObservedValue, SignaledDeviceTopic, StateObservationFeed, device_of,
};
use crate::wire::ObservationFailure;

/// The net read of a topic whose source signals every change, for when that source is down.
pub(super) const SAFETY_INTERVAL: Duration = Duration::from_secs(30);

type Application = Arc<DaemonApplication>;

/// The daemon's observer, asking for `operation`. It owns every finite lease the reads take (one
/// per read, released by the read itself): the subscription is never a Session owner, and a client
/// that left holds nothing.
pub(super) fn observer(kind: SessionClientKind, operation: &str) -> TrailResult<SessionOwnerRequest> {
    observer_for(kind, operation, format!("observation-{operation}"))
}

pub(super) fn observer_for(
    kind: SessionClientKind,
    operation: &str,
    correlation_id: impl Into<String>,
) -> TrailResult<SessionOwnerRequest> {
    SessionOwnerRequest::new(kind, OBSERVER_CLIENT_INSTANCE_ID, operation, correlation_id, None)
}

/// A topic of one device that asks `read` at start, after each signal of `signals`, when the device
/// comes back, and every `safety_interval`.
pub(super) fn device_topic<Value, Opening, Reading>(
    application: &Application,
    name: &'static str,
    safety_interval: Duration,
    signals: impl Fn(Application, DeviceId, ObservationKey) -> Opening + Send + Sync + 'static,
    read: impl Fn(Application, DeviceId, ObservationKey) -> Reading + Send + Sync + 'static,
) -> SignaledDeviceTopic<Value>
where
    Value: ObservedValue,
    Opening: Future<Output = TrailResult<EventStream<()>>> + Send + 'static,
    Reading: Future<Output = TrailResult<Value>> + Send + 'static,
{
    let (opening, recovering, reading) = (application.clone(), application.clone(), application.clone());
    SignaledDeviceTopic::new(
        name,
        Some(safety_interval),
        Arc::new(move |device_id, key| {
            let signals = signals(opening.clone(), device_id, key);
            Box::pin(async move { signals.await.map_err(ObservationFailure::from) })
        }),
        Arc::new(move || recovering.device_availability_changes()),
        Arc::new(move |device_id, key| {
            let read = read(reading.clone(), device_id, key);
            Box::pin(async move { read.await.map_err(ObservationFailure::from) })
        }),
    )
}

/// A topic of one device set up anew for each key; an error of `build` refuses the subscription.
pub(super) fn keyed_topic<Value: ObservedValue>(
    name: &'static str,
    build: impl Fn(&ObservationKey) -> TrailResult<SignaledDeviceTopic<Value>> + Send + Sync + 'static,
) -> ObservationTopicDescriptor {
    state_topic(name, ObservationTopicScope::Device, move |key| build(key)?.feed(key))
}

/// A topic of one device whose value is a sample: read every `interval` while somebody subscribes,
/// whatever the number of subscribers. `validate` refuses the subscription.
pub(super) fn sampled_topic<Value, Reading>(
    application: &Application,
    name: &'static str,
    interval: Duration,
    validate: impl Fn(&ObservationKey) -> TrailResult<()> + Send + Sync + 'static,
    read: impl Fn(Application, DeviceId, ObservationKey) -> Reading + Send + Sync + 'static,
) -> ObservationTopicDescriptor
where
    Value: ObservedValue,
    Reading: Future<Output = TrailResult<Value>> + Send + 'static,
{
    let (application, read) = (application.clone(), Arc::new(read));
    state_topic(name, ObservationTopicScope::Device, move |key| {
        validate(key)?;
        let (device_id, key) = (device_of(name, key)?, key.clone());
        let (application, read) = (application.clone(), read.clone());
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, read) = (application.clone(), read.clone());
            let (device_id, key) = (device_id.clone(), key.clone());
            Box::pin(async move {
                let source = PollingObservationSource::new(interval, move || {
                    let reading = read(application.clone(), device_id.clone(), key.clone());
                    async move {
                        Ok(match reading.await {
                            Ok(data) => ObservationReading::Available { data },
                            Err(error) => ObservationReading::unavailable(error.into()),
                        })
                    }
                });
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut samples = source.values();
                    while let Some(sample) = samples.next().await {
                        values.send(sample?);
                    }
                    Ok(())
                }))
            })
        })))
    })
}

pub(super) fn required_parameter<'a>(key: &'a ObservationKey, name: &str) -> TrailResult<&'a str> {
    key.parameters.get(name).map(String::as_str).filter(|value| !value.is_empty()).ok_or_else(|| {
        TrailError::new(TrailErrorCode::InvalidArgument, format!("The {} topic needs the {name} parameter.", key.topic))
            .detail("field", format!("params.{name}"))
    })
}

/// The first parameter of `key` that `allowed` does not name: it would only split the shared
/// observation.
pub(super) fn unknown_parameter<'a>(key: &'a ObservationKey, allowed: &[&str]) -> Option<&'a str> {
    let allowed: BTreeSet<&str> = allowed.iter().copied().collect();
    key.parameters.keys().map(String::as_str).find(|name| !allowed.contains(name))
}
