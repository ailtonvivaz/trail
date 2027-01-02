//! The topics of `/v0/observations`, each over the source its REST twin reads. A topic is here only
//! when this daemon has its real source.

mod applications;
mod camera;
mod captures;
mod command_link;
mod crashes;
mod device_topic;
mod devices;
mod drivers;
mod instances;
mod location;
mod microphone;
mod pairings;
mod platform_setup;
mod posture;
mod scenarios;
mod screen;
mod screen_reader;
mod settings;
mod sound_output;
mod tools;

pub(super) use settings::remote_access;

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use trail_api::ProtocolVersion;
use trail_base::{EventStream, TrailError, TrailErrorCode};
use trail_client::installation::TrailCommandLink;
use trail_daemon_application::DaemonApplication;
use trail_stream::ObservationTopicClass;

use super::{
    ObservationFeed, ObservationKey, ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope,
    ObservedValue, SignaledObservationSource, StateObservationFeed,
};
use crate::wire::ObservationFailure;

const CORRELATION: &str = ObservationTopicRegistry::PAYLOAD_CORRELATION_ID;
const VERSION: ProtocolVersion = ProtocolVersion::CURRENT;

/// Every topic of `application`, in the order `observe.welcome` announces them.
pub(super) fn topics(application: &Arc<DaemonApplication>) -> Vec<ObservationTopicDescriptor> {
    let speech = screen_reader::speech_follower(application);
    // Recordings keep what the reader says, read by the same follower as the screen reader topics.
    let recorded = speech.clone();
    application.share_screen_reader_speech(Arc::new(move |device_id| recorded.utterances(device_id)));
    vec![
        devices::devices(application),
        devices::sessions(application),
        applications::application_context(application),
        crashes::crashes(application),
        screen::perception(application),
        screen::accessibility_tree(application),
        screen::screen_gate(application),
        posture::fold(application),
        tools::performance(application),
        tools::simulator_services(application),
        tools::accessibility_settings(application),
        tools::react_native(application),
        tools::network_traffic(application),
        tools::biometric_enrollment(application),
        tools::permissions(application),
        screen_reader::screen_reader(application),
        screen_reader::screen_reader_cursor(application, &speech),
        screen_reader::screen_reader_speech(&speech),
        tools::network_condition(application),
        location::location(application),
        location::location_places(application),
        settings::deep_links(application),
        applications::app_data_sources(application),
        applications::app_data_content(application),
        applications::app_data_table(application),
        camera::camera(application),
        microphone::microphone(application),
        microphone::microphone_presets(application),
        microphone::microphone_input_level(application),
        microphone::microphone_driver(application),
        sound_output::sound_output(application),
        camera::host_cameras(application),
        posture::screen_geometry(application),
        location::location_trip(application),
        location::location_trip_path(application),
        instances::instances(application),
        scenarios::scenario_run(application),
        drivers::device_drivers(application),
        captures::captures(application),
        devices::device_art(application),
        settings::quit_settings(application),
        settings::capture_settings(application),
        platform_setup::platform_setup(application),
        devices::host_readiness(application),
        settings::toolsets(application),
        settings::network_sharing(application),
        settings::web_mirror(application),
        command_link::command_link(TrailCommandLink::current()),
        applications::applications(application),
        tools::regional(application),
        posture::rotation_lock(application),
        pairings::device_pairings(application),
        settings::physical_device_preferences(application),
        pairings::adb_local_network_blocked(application),
        pairings::adb_server_restart_offered(application),
    ]
}

type FeedResult = Result<Arc<dyn ObservationFeed>, ObservationFailure>;

/// A topic with one value for the whole daemon, whose feed `make` builds for each key.
fn global_state(
    name: &str,
    make: impl Fn(&ObservationKey) -> FeedResult + Send + Sync + 'static,
) -> ObservationTopicDescriptor {
    state_topic(name, ObservationTopicScope::Global, make)
}

fn state_topic(
    name: &str,
    scope: ObservationTopicScope,
    make: impl Fn(&ObservationKey) -> FeedResult + Send + Sync + 'static,
) -> ObservationTopicDescriptor {
    ObservationTopicDescriptor {
        name: name.to_owned(),
        topic_class: ObservationTopicClass::State,
        scope,
        make_feed: Arc::new(move |key, _| {
            let feed = make(&key);
            Box::pin(async move { feed })
        }),
    }
}

/// A feed that reads its value again after each signal, and at least every `safety_interval` when
/// there is one. An unchanged reading is not sent.
fn signaled_feed<Value: ObservedValue, Reading>(
    name: &'static str,
    safety_interval: Option<Duration>,
    debounce: Duration,
    signals: impl Fn() -> EventStream<()> + Send + Sync + 'static,
    read: impl Fn() -> Reading + Send + Sync + 'static,
) -> FeedResult
where
    Reading: Future<Output = Result<Value, TrailError>> + Send + 'static,
{
    let signals = Arc::new(signals);
    let read = Arc::new(read);
    let source = SignaledObservationSource {
        safety_interval,
        ..SignaledObservationSource::new(
            name,
            debounce,
            Arc::new(move || {
                let signals = signals.clone();
                Box::pin(async move { Ok(signals()) })
            }),
            Arc::new(move || {
                let reading = read();
                Box::pin(async move { reading.await.map_err(ObservationFailure::from) })
            }),
        )
    };
    Ok(Arc::new(StateObservationFeed::new(move || {
        let source = source.clone();
        Box::pin(async move { Ok(source.values()) })
    })))
}

/// Refuses a key with parameters for a topic that takes none.
fn refuse_parameters(key: &ObservationKey) -> Result<(), TrailError> {
    let Some(unknown) = key.parameters.keys().next() else { return Ok(()) };
    Err(TrailError::new(TrailErrorCode::InvalidArgument, format!("The {} topic does not take parameters.", key.topic))
        .detail("field", format!("params.{unknown}")))
}
