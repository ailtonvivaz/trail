//! The device's microphone, the presets of each app, the levels of the Mac's inputs and the Trail
//! Microphone driver.

use std::sync::Arc;
use std::time::Duration;

use trail_api as api;
use trail_base::{Buffering, TrailError, TrailErrorCode, event_stream, merged_signals};
use trail_daemon_application::DaemonApplication;
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{HostMicrophoneRecording, MicrophoneSelection};

use super::{refuse_parameters, signaled_feed, state_topic};
use crate::observations::{
    ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope, StateObservationFeed, device_of,
};

static LOG: Logger = Logger::new(Area::Daemon, "observations");

fn invalid(message: &str, field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", field)
}

/// `microphonePresets` (global, state): one app's preset library, read again after each write.
pub(super) fn microphone_presets(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("microphonePresets", ObservationTopicScope::Global, move |key| {
        let application_id = match key.parameters.get("applicationId") {
            Some(application_id) if key.parameters.len() == 1 => application_id.clone(),
            _ => {
                return Err(invalid("The microphonePresets topic requires an application ID.", "applicationId").into());
            }
        };
        MicrophoneSelection::validate_application_id(&application_id)?;
        let (signals, reading) = (application.clone(), application.clone());
        let (observed, read) = (application_id.clone(), application_id);
        signaled_feed(
            "microphonePresets",
            None,
            Duration::ZERO,
            move || signals.microphone_preset_changes(&observed),
            move || {
                let (application, application_id) = (reading.clone(), read.clone());
                async move {
                    let library = application.microphone_presets(&application_id)?;
                    Ok(trail_daemon_operations::microphone_preset_collection(&library))
                }
            },
        )
    })
}

/// `microphoneInputLevel` (global, state): the live level of one of the Mac's inputs. The input is
/// open only while someone subscribes. Subscribing never asks for access: without it the value says
/// why, and the daemon tries again when access or the Mac's inputs change.
pub(super) fn microphone_input_level(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("microphoneInputLevel", ObservationTopicScope::Global, move |key| {
        if key.parameters.keys().any(|name| name != "input") {
            return Err(invalid("The microphoneInputLevel topic takes only an input.", "input").into());
        }
        let input = key.parameters.get("input").cloned();
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, input) = (application.clone(), input.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut changes = application.host_microphone_changes();
                    loop {
                        // `None` marks a capture that stopped on its own.
                        let (sink, mut levels) = event_stream::<Option<f64>>(Buffering::Newest(1));
                        let (measured, failed) = (sink.clone(), sink.clone());
                        // Opening an input can block for as long as the system's sound service takes. When
                        // the observer leaves meanwhile, the recording stops as soon as it opens.
                        let (host, chosen) = (application.clone(), input.clone());
                        let opened = tokio::task::spawn_blocking(move || {
                            host.monitor_host_microphone(
                                chosen.as_deref(),
                                Arc::new(move |level| {
                                    measured.send(Some(level));
                                }),
                                Arc::new(move || {
                                    failed.send(None);
                                }),
                            )
                            .map(|recording| recording.map(Measuring))
                        });
                        let recording = opened.await.unwrap_or_else(|error| {
                            LOG.debug("Opening the Mac input ended early", &[("error", LogValue::error(&error))]);
                            Err(TrailError::new(
                                TrailErrorCode::CapabilityUnavailable,
                                "The Mac's microphone is unavailable.",
                            ))
                        });
                        let recording = match recording {
                            Ok(Some(recording)) => recording,
                            Ok(None) => {
                                values.send(unavailable("unavailable"));
                                return Ok(());
                            }
                            Err(error) => {
                                LOG.debug("Mac input not measured", &[("error", LogValue::error(&error))]);
                                values.send(unavailable(input_level_reason(&error)));
                                if changes.next().await.is_none() {
                                    return Ok(());
                                }
                                continue;
                            }
                        };
                        values.send(measured_level(0.0));
                        while let Some(Some(level)) = levels.next().await {
                            values.send(measured_level(level));
                        }
                        drop(recording);
                        sink.finish();
                        values.send(unavailable("input_gone"));
                        if changes.next().await.is_none() {
                            return Ok(());
                        }
                    }
                }))
            })
        })))
    })
}

/// Stops the measurement when the capture fails or the last observer leaves.
struct Measuring(Box<dyn HostMicrophoneRecording>);

impl Drop for Measuring {
    fn drop(&mut self) {
        self.0.stop();
    }
}

fn measured_level(level: f64) -> api::MicrophoneInputLevel {
    api::MicrophoneInputLevel { level: Some(level), unavailable_reason: None }
}

fn unavailable(reason: &str) -> api::MicrophoneInputLevel {
    api::MicrophoneInputLevel { level: None, unavailable_reason: Some(reason.to_owned()) }
}

fn input_level_reason(error: &TrailError) -> &'static str {
    let denied =
        error.details.iter().any(|field| field.key == "reason" && field.value == "microphone_permission_denied");
    if denied {
        "microphone_permission_denied"
    } else if error.code == TrailErrorCode::TargetNotFound {
        "input_gone"
    } else {
        "unavailable"
    }
}

/// `microphoneDriver` (global, state): Trail Microphone and the open simulators without sound.
/// Read again after a driver change, a device starting or stopping, or a change of the Mac's audio
/// devices.
pub(super) fn microphone_driver(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("microphoneDriver", ObservationTopicScope::Global, move |key| {
        refuse_parameters(key)?;
        let (signals, reading) = (application.clone(), application.clone());
        signaled_feed(
            "microphoneDriver",
            None,
            Duration::from_millis(300),
            move || signals.microphone_driver_changes(),
            move || {
                let application = reading.clone();
                async move {
                    let report = application.microphone_driver_status().await?;
                    trail_daemon_operations::microphone_driver_report(&report)
                }
            },
        )
    })
}

/// `microphone` (device, state): the device's microphone, sent by its controller at each change.
pub(super) fn microphone(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("microphone", ObservationTopicScope::Device, move |key| {
        let device_id = device_of("microphone", key)?;
        refuse_parameters(key)?;
        let application = application.clone();
        if device_id.is_instance()
            && let Some(changes) = application.runtime().instances().microphone_updates(&device_id)?
        {
            let owner =
                super::device_topic::observer(trail_runtime::SessionClientKind::Daemon, "tools.microphone.observe")?;
            let (choices, chosen) = (application.clone(), device_id.clone());
            let signals = move || merged_signals(vec![changes(), choices.microphone_choices(&chosen)]);
            return signaled_feed("microphone", None, Duration::ZERO, signals, move || {
                let (app, id, owner) = (application.clone(), device_id.clone(), owner.clone());
                async move { trail_wire::microphone_state(&app.microphone(&id, &owner).await?) }
            });
        }
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, device_id) = (application.clone(), device_id.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut states = application.microphone_changes(&device_id);
                    while let Some(state) = states.next().await {
                        values.send(trail_wire::microphone_state(&state)?);
                    }
                    Ok(())
                }))
            })
        })))
    })
}
