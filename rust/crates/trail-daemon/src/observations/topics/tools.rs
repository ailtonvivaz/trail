//! The slow tool states: performance, accessibility settings, React Native, network traffic and its
//! condition, biometric enrollment, permissions, language and region. Each is the finite read its REST route does, with the same
//! payload. Performance is a sample by nature and stays on its interval; the others are read again
//! on the change signal of their source, with a safety read for a change nothing signals.

use std::sync::Arc;
use std::time::Duration;

use trail_api as api;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult, merged_signals};
use trail_daemon_application::DaemonApplication;
use trail_diagnostics::PerformanceSampleRequest;
use trail_runtime::SessionClientKind::Daemon;
use trail_tools::{AccessibilitySettingsReadMode, PermissionContract};

use super::device_topic::{
    SAFETY_INTERVAL, device_topic, keyed_topic, observer, observer_for, required_parameter, sampled_topic,
    unknown_parameter,
};
use super::{CORRELATION, VERSION, refuse_parameters};
use crate::observations::{
    ObservationKey, ObservationPollExceptions, ObservationTopicDescriptor, SignaledDeviceTopic, device_of,
};

/// `performance`: the latest sample of `POST /v0/tools/performance/sample`. Parameters:
/// `applicationId`, `processId` (a positive integer), both optional.
pub(super) fn performance(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    sampled_topic(
        application,
        "performance",
        Duration::from_millis(1_500),
        |key| performance_request(key).map(drop),
        |application, device_id, key| async move {
            let owner = observer(Daemon, "tools.performance.sample")?;
            let sample = application.sample_performance(&device_id, &performance_request(&key)?, &owner).await?;
            trail_wire::performance_sample(&sample, CORRELATION, VERSION)
        },
    )
}

fn performance_request(key: &ObservationKey) -> TrailResult<PerformanceSampleRequest> {
    let process_id = match key.parameters.get("processId") {
        Some(text) => Some(text.parse().map_err(|_| {
            TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!("The processId parameter of the {} topic must be an integer.", key.topic),
            )
            .detail("field", "params.processId")
        })?),
        None => None,
    };
    PerformanceSampleRequest::new(key.parameters.get("applicationId").cloned(), process_id)
}

/// `simulatorServices`: the device's Simulator profile, as its read answers it. Every change goes
/// through the daemon's profile controller, which signals it, and a guest job the profile keeps off
/// that exits by itself is an exit of its host process. The device booting or shutting down shows on
/// the safety interval. Parameters: `bundleId` (also what that installed app declares), optional.
pub(super) fn simulator_services(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    device_topic(
        application,
        "simulatorServices",
        SAFETY_INTERVAL,
        |application, device_id, _| async move { Ok(application.simulator_profile().changes(&device_id)) },
        |application, device_id, key| async move {
            let bundle_id = key.parameters.get("bundleId").map(String::as_str);
            let profile = application.simulator_profile();
            let report = profile.report_with_application(Some(&device_id), bundle_id).await?;
            Ok(trail_wire::simulator_profile(&report, CORRELATION, VERSION))
        },
    )
    .descriptor()
}

/// `accessibilitySettings`: the device's accessibility settings. Read again when the daemon changes
/// one and when the platform says one changed outside Trail. A physical iPhone has no reliable push
/// for them: there the `ios_device_settings` poll exception is the timer. Parameters: `mode` (`fast`
/// or `full`, `full` when absent).
pub(super) fn accessibility_settings(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("accessibilitySettings", move |key| {
        accessibility_settings_mode(key)?;
        let device_id = device_of("accessibilitySettings", key)?;
        let exception = ObservationPollExceptions::IOS_DEVICE_SETTINGS;
        let polled = device_id.namespace() == DeviceNamespace::IosDevice;
        let interval = if polled { exception.interval } else { SAFETY_INTERVAL };
        let topic = device_topic(
            &application,
            "accessibilitySettings",
            interval,
            |application, device_id, _| async move {
                Ok(application.observe_accessibility_setting_changes(&device_id).await)
            },
            |application, device_id, key| async move {
                let owner = observer(Daemon, "tools.accessibility.settings.read")?;
                let mode = accessibility_settings_mode(&key)?;
                let settings = application.read_accessibility_settings(&device_id, mode, &owner).await?;
                trail_wire::accessibility_settings(&settings, CORRELATION, VERSION)
            },
        );
        Ok(SignaledDeviceTopic { poll_exception: polled.then_some(exception), ..topic })
    })
}

fn accessibility_settings_mode(key: &ObservationKey) -> TrailResult<AccessibilitySettingsReadMode> {
    let Some(text) = key.parameters.get("mode") else { return Ok(AccessibilitySettingsReadMode::Full) };
    AccessibilitySettingsReadMode::from_raw(text).ok_or_else(|| {
        TrailError::new(TrailErrorCode::InvalidArgument, "Unknown accessibility settings mode.")
            .detail("field", "params.mode")
    })
}

/// `reactNative`: the app's React Native inspection status. Read again when an app is displaced or
/// reconnected and when the process behind the Metro the last read found exits. Metro starting, or
/// listing another target, has no event: the read on a timer is the `metro_start` poll exception.
/// Parameters: `applicationId`.
pub(super) fn react_native(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("reactNative", move |key| {
        required_parameter(key, "applicationId")?;
        let exception = ObservationPollExceptions::METRO_START;
        let topic = device_topic(
            &application,
            "reactNative",
            exception.interval,
            |application, device_id, key| async move {
                application.react_native_changes(&device_id, required_parameter(&key, "applicationId")?)
            },
            |application, device_id, key| async move {
                let application_id = required_parameter(&key, "applicationId")?;
                let owner = observer(Daemon, "tools.reactNative.status")?;
                let status = application.react_native_status(&device_id, application_id, &owner).await?;
                Ok(trail_wire::react_native_status(&status, &device_id, application_id, CORRELATION, VERSION))
            },
        );
        Ok(SignaledDeviceTopic { poll_exception: Some(exception), ..topic })
    })
}

/// `networkTraffic`: the device's network capture, read again when it changes (start, stop,
/// attachment or inspector change). The open connection count moves with every request and is not
/// signaled: it shows on the safety interval.
pub(super) fn network_traffic(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    device_topic(
        application,
        "networkTraffic",
        SAFETY_INTERVAL,
        |application, device_id, _| async move { Ok(application.network_traffic_changes(&device_id)) },
        |application, device_id, _| async move {
            let state = application.network_traffic_state(&device_id).await?;
            trail_wire::network_traffic_state(&state, CORRELATION, VERSION)
        },
    )
    .descriptor()
}

/// `networkCondition` (device, state): the condition of the device's current traffic. Unavailable
/// while the device has no traffic, or one that cannot be shaped (the JavaScript source, a traffic
/// starting or stopping). The condition lives in the daemon's proxy, so every change goes through
/// the daemon: read again after each apply, clear or reconcile and each change of the traffic.
pub(super) fn network_condition(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("networkCondition", move |key| {
        refuse_parameters(key)?;
        Ok(device_topic(
            &application,
            "networkCondition",
            SAFETY_INTERVAL,
            |application, device_id, _| async move {
                Ok(merged_signals(vec![
                    application.network_condition_changes(),
                    application.network_traffic_changes(&device_id),
                ]))
            },
            |application, device_id, _| async move {
                let traffic = application.network_traffic_state(&device_id).await?;
                let traffic_id = traffic.traffic_id.filter(|traffic_id| !traffic_id.is_empty()).ok_or_else(|| {
                    TrailError::new(
                        TrailErrorCode::TargetNotFound,
                        "The device has no network traffic; start one to shape its network.",
                    )
                    .detail("deviceId", device_id.as_str())
                })?;
                let condition = application.network_condition_state(&traffic_id).await?;
                trail_wire::network_condition_state(&condition, CORRELATION, VERSION)
            },
        ))
    })
}

/// `biometricEnrollment`: whether the device has a face or fingerprint enrolled. Read again on
/// Trail's own enrollment changes, the platform's enrollment signal and, on the Android Emulator
/// (enrolled from Settings), the screen change signal.
pub(super) fn biometric_enrollment(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let topic = device_topic(
        application,
        "biometricEnrollment",
        SAFETY_INTERVAL,
        |application, device_id, _| async move {
            let owner = observer(Daemon, "tools.biometrics.observe-enrollment")?;
            Ok(application.observe_biometric_enrollment_changes(&device_id, &owner).await)
        },
        |application, device_id, _| async move {
            let owner = observer(Daemon, "tools.biometrics.get-enrollment")?;
            let enrollment = application.get_biometric_enrollment(&device_id, &owner).await?;
            trail_wire::biometric_enrollment(&enrollment, CORRELATION, VERSION)
        },
    );
    keyed_topic("biometricEnrollment", move |key| {
        let device = device_of("biometricEnrollment", key)?;
        Ok(follow_decisions(&device, topic.clone()))
    })
}

/// `permissions` (device, state): one application's permissions. Read again when the device's
/// provider signals a possible change and on the provider's safety interval. Parameters:
/// `applicationId`.
pub(super) fn permissions(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("permissions", move |key| {
        permissions_application(key)?;
        let device = device_of("permissions", key)?;
        let safety_interval = application.permissions_safety_interval(&device);
        let topic = device_topic(&application, "permissions", safety_interval, permission_changes, permission_list);
        Ok(follow_decisions(&device, topic))
    })
}

// The engines acknowledge a complete decision, not a burst of OS notifications. If a reset and
// a grant share a debounce window, the grant can equal the last published value and leave a
// second client showing the reset indefinitely. Read each acknowledgement without that delay.
fn follow_decisions<Value>(device: &DeviceId, mut topic: SignaledDeviceTopic<Value>) -> SignaledDeviceTopic<Value> {
    if device.is_instance() {
        topic.debounce = Duration::ZERO;
    }
    topic
}

async fn permission_changes(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    key: ObservationKey,
) -> TrailResult<EventStream<()>> {
    let owner = observer(Daemon, "tools.permissions.observe")?;
    application.observe_permission_changes(&device_id, permissions_application(&key)?, &owner).await
}

async fn permission_list(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    key: ObservationKey,
) -> TrailResult<api::AppPermissionsResponse> {
    let owner = observer(Daemon, "tools.permissions.list")?;
    let permissions = application.list_app_permissions(&device_id, permissions_application(&key)?, &owner).await?;
    trail_wire::app_permissions(&permissions, CORRELATION, VERSION)
}

/// The application a permissions key names. An unknown parameter would only split the shared
/// observation, and a missing or malformed application would be an unavailable reading that never
/// changes: both refuse the subscription.
fn permissions_application(key: &ObservationKey) -> TrailResult<&str> {
    let invalid = |parameter: &str, message: &str| {
        TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", format!("params.{parameter}"))
    };
    if let Some(unknown) = unknown_parameter(key, &["applicationId"]) {
        return Err(invalid(unknown, "The topic does not take this parameter."));
    }
    let application_id = key.parameters.get("applicationId").filter(|application_id| !application_id.is_empty());
    let application_id =
        application_id.ok_or_else(|| invalid("applicationId", "The permissions topic needs an application."))?;
    PermissionContract::validate(application_id)
        .map_err(|_| invalid("applicationId", "The application identifier is not valid."))?;
    Ok(application_id)
}

/// `regional` (device, state): language, region, time zone and time. Read again after every change
/// made through the daemon and when the device itself changes, with a 30 s safety read.
pub(super) fn regional(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    const REGIONAL: &str = "observation-regional";
    device_topic(
        application,
        "regional",
        SAFETY_INTERVAL,
        |application, device_id, _| async move {
            let owner = observer_for(Daemon, "regional.observe-changes", REGIONAL)?;
            Ok(application.observe_regional_changes(&device_id, &owner))
        },
        |application, device_id, _| async move {
            let owner = observer_for(Daemon, "regional.get", REGIONAL)?;
            let settings = application.regional_settings(&device_id, &owner).await?;
            trail_wire::regional_settings_response(&settings, CORRELATION, VERSION)
        },
    )
    .descriptor()
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use crate::observations::ObservationEmitter;
    use std::sync::atomic::{AtomicBool, Ordering};
    use trail_base::{Buffering, ChangeSignal, OwnedTask, event_stream};

    #[tokio::test(start_paused = true)]
    async fn an_instance_reset_and_grant_are_observable_within_one_system_debounce_window() {
        for namespace in [DeviceNamespace::IosInstance, DeviceNamespace::AndroidInstance] {
            let device = DeviceId::new(namespace, "a".repeat(32)).unwrap();
            let key = ObservationKey::new("permissions", Some(device.clone()), Default::default());
            let changes = ChangeSignal::<()>::new();
            let signals = changes.clone();
            let granted = Arc::new(AtomicBool::new(true));
            let state = granted.clone();
            let topic = SignaledDeviceTopic::new(
                "permissions",
                Some(Duration::from_secs(30)),
                Arc::new(move |_, _| {
                    let stream = signals.changes(None);
                    Box::pin(async move { Ok(stream) })
                }),
                Arc::new(|| merged_signals(Vec::new())),
                Arc::new(move |_, _| {
                    let value = state.load(Ordering::SeqCst);
                    Box::pin(async move { Ok(value) })
                }),
            );
            let emulator = DeviceId::new(DeviceNamespace::AndroidEmulator, "Example").unwrap();
            let debounce = topic.debounce;
            assert_eq!(follow_decisions(&emulator, topic.clone()).debounce, debounce);
            let feed = follow_decisions(&device, topic).feed(&key).unwrap();
            let (sender, mut bodies) = event_stream(Buffering::Unbounded);
            let _running = OwnedTask::spawn(async move {
                let emitter = ObservationEmitter::new(move |body| {
                    sender.send(body);
                    Box::pin(async {})
                });
                feed.run(emitter).await.unwrap();
            });
            let started = tokio::time::Instant::now();
            for (step, expected) in [true, false, true].into_iter().enumerate() {
                if step > 0 {
                    granted.store(expected, Ordering::SeqCst);
                    changes.notify_all();
                }
                let bytes = tokio::time::timeout(debounce, bodies.next()).await.unwrap().unwrap();
                let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                assert_eq!(value["data"], expected);
            }
            assert!(started.elapsed() < debounce);
        }
    }
}
