//! The device's real screen reader: its state, the element under its cursor and what it says.

use std::sync::Arc;

use trail_base::{Buffering, EventStream, OwnedTask, event_stream, merged_signals};
use trail_daemon_application::DaemonApplication;
use trail_daemon_operations::screen_reader_read_response;
use trail_daemon_runtime::ScreenReaderStateChange;
use trail_runtime::SessionClientKind::Unknown;
use trail_stream::ObservationTopicClass;

use super::device_topic::{SAFETY_INTERVAL, device_topic, keyed_topic, observer};
use super::{CORRELATION, VERSION, refuse_parameters};
use crate::observations::{
    DaemonScreenReaderSpeechFollower, FlowObservationFeed, ObservationFeed, ObservationTopicDescriptor,
    ObservationTopicScope, SpeechFollowing, device_of,
};
use crate::wire::ObservationFailure;

/// The application's speech follower: one reader of each device's speech journal.
pub(super) fn speech_follower(application: &Arc<DaemonApplication>) -> DaemonScreenReaderSpeechFollower {
    let (signaling, recovering, reading) =
        (Arc::downgrade(application), Arc::downgrade(application), Arc::downgrade(application));
    let recoveries = move || match recovering.upgrade() {
        Some(application) => application.device_availability_changes(),
        None => {
            let (sender, over) = event_stream(Buffering::Newest(1));
            sender.finish();
            over
        }
    };
    DaemonScreenReaderSpeechFollower::new(SpeechFollowing {
        recoveries: Arc::new(recoveries),
        ..SpeechFollowing::new(
            Arc::new(move |device_id| {
                let application = signaling.upgrade();
                Box::pin(async move {
                    let application = application.ok_or(ObservationFailure::Cancelled)?;
                    let owner = observer(Unknown, "tools.screenReader.speech.observe-changes")?;
                    Ok(application.screen_reader_speech_signals(&device_id, &owner).await?)
                })
            }),
            Arc::new(move |device_id, mark| {
                let application = reading.upgrade();
                Box::pin(async move {
                    let application = application.ok_or(ObservationFailure::Cancelled)?;
                    let owner = observer(Unknown, "tools.screenReader.speech.read")?;
                    Ok(application.screen_reader_speech(&device_id, mark.as_ref(), &owner).await?)
                })
            }),
        )
    })
}

/// `screenReader` (device, state): on or off and which reader. Read again after every switch made
/// through the daemon (any client) and when the platform's accessibility preferences change, with a
/// 30 s safety read. A physical iPhone is pushed too, so it has no timer of its own.
pub(super) fn screen_reader(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("screenReader", move |key| {
        refuse_parameters(key)?;
        Ok(device_topic(
            &application,
            "screenReader",
            SAFETY_INTERVAL,
            |application, device_id, _| async move { Ok(application.observe_screen_reader_state_changes(&device_id).await) },
            |application, device_id, _| async move {
                let owner = observer(Unknown, "tools.screenReader.state")?;
                let unchanged = ScreenReaderStateChange::default();
                let state = application.screen_reader_state(&device_id, unchanged, &owner).await?;
                trail_wire::screen_reader_state_response(&state, CORRELATION, VERSION)
            },
        ))
    })
}

/// `screenReaderCursor` (device, state): the element under the reader's cursor (unavailable while
/// the reader is off). Read again after every command or cursor move made through the daemon and
/// whenever the reader speaks (a touch on the device or the mirror moves the cursor without a
/// command), with a 30 s safety read.
pub(super) fn screen_reader_cursor(
    application: &Arc<DaemonApplication>,
    follower: &DaemonScreenReaderSpeechFollower,
) -> ObservationTopicDescriptor {
    let (application, follower) = (application.clone(), follower.clone());
    keyed_topic("screenReaderCursor", move |key| {
        refuse_parameters(key)?;
        let follower = follower.clone();
        Ok(device_topic(
            &application,
            "screenReaderCursor",
            SAFETY_INTERVAL,
            move |application, device_id, _| {
                let spoken = spoken(follower.utterances(&device_id));
                async move { Ok(merged_signals(vec![application.screen_reader_changes(&device_id), spoken])) }
            },
            |application, device_id, _| async move {
                let owner = observer(Unknown, "tools.screenReader.cursor.read")?;
                let read = application.screen_reader_read(&device_id, "cursor", None, &owner).await?;
                screen_reader_read_response(&read, CORRELATION, VERSION)
            },
        ))
    })
}

/// One signal per batch of phrases.
fn spoken<Batch: Send + 'static>(mut batches: EventStream<Batch>) -> EventStream<()> {
    let (sender, signals) = event_stream(Buffering::Newest(1));
    let signal = sender.clone();
    let relay = OwnedTask::spawn(async move {
        while batches.next().await.is_some() {
            signal.send(());
        }
        signal.finish();
    });
    sender.on_termination(move |_| drop(relay));
    signals
}

/// `screenReaderSpeech` (device, flow): every phrase the reader says from the subscription on, one
/// event per phrase in mark order. A command's receipt carries its phrases too; they also come here,
/// so a client keeps the highest mark it has and skips the ones it already showed.
pub(super) fn screen_reader_speech(follower: &DaemonScreenReaderSpeechFollower) -> ObservationTopicDescriptor {
    let follower = follower.clone();
    ObservationTopicDescriptor {
        name: "screenReaderSpeech".to_owned(),
        topic_class: ObservationTopicClass::Flow,
        scope: ObservationTopicScope::Device,
        make_feed: Arc::new(move |key, _| {
            let follower = follower.clone();
            Box::pin(async move {
                refuse_parameters(&key)?;
                let device_id = device_of("screenReaderSpeech", &key)?;
                Ok(Arc::new(FlowObservationFeed::stream(move || {
                    let mut batches = follower.utterances(&device_id);
                    Box::pin(async move {
                        let (sender, phrases) = event_stream(Buffering::Unbounded);
                        let relayed = sender.clone();
                        let relay = OwnedTask::spawn(async move {
                            while let Some(batch) = batches.next().await {
                                for utterance in &batch {
                                    relayed.send(trail_wire::screen_reader_utterance(utterance));
                                }
                            }
                            relayed.finish();
                        });
                        sender.on_termination(move |_| drop(relay));
                        Ok(phrases)
                    })
                })) as Arc<dyn ObservationFeed>)
            })
        }),
    }
}
