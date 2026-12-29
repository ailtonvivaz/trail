//! The applications on a device and what each one keeps in its data folder.

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use trail_base::{DeviceId, DevicePlatform, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_diagnostics::{AppDataLimits, AppDataListSourcesRequest, AppDataReadContentRequest, AppDataReadTableRequest};
use trail_runtime::SessionClientKind::Daemon;
use trail_runtime::SessionOwnerRequest;

use super::device_topic::{
    SAFETY_INTERVAL, device_topic, keyed_topic, observer_for, required_parameter, unknown_parameter,
};
use super::{CORRELATION, VERSION, state_topic};
use crate::observations::{
    ObservationKey, ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope, ObservedValue,
    SignaledDeviceTopic, StateObservationFeed, device_of,
};

/// `applicationContext` (device, state): what is in front on the device, as the Session reduces it.
/// One Session per shared observation, owned by the daemon's observer and released when the feed
/// stops, when the device stops or when nobody subscribes.
pub(super) fn application_context(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("applicationContext", ObservationTopicScope::Device, move |key| {
        let device_id = device_of("applicationContext", key)?;
        let owner = observer_for(Daemon, "application.context.observe", "observation-application-context")?;
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, device_id, owner) = (application.clone(), device_id.clone(), owner.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let observation = application.observe_application_context(&device_id, &owner).await?;
                    let (mut current, mut updates) = (observation.initial, observation.updates);
                    values.send(trail_wire::application_context(&current, CORRELATION, VERSION)?);
                    while let Some(snapshot) = updates.next().await {
                        if snapshot == current.snapshot {
                            continue;
                        }
                        current.snapshot = snapshot;
                        values.send(trail_wire::application_context(&current, CORRELATION, VERSION)?);
                    }
                    Ok(())
                }))
            })
        })))
    })
}

/// `applications` (device, state): the installed applications. Read when an application is
/// installed, updated or removed, by Trail or anything else, with a 30 s safety read.
pub(super) fn applications(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    const APPLICATIONS: &str = "observation-applications";
    let mut topic = device_topic(
        application,
        "applications",
        SAFETY_INTERVAL,
        |application, device_id, _| async move {
            let owner = observer_for(Daemon, "applications.observe-changes", APPLICATIONS)?;
            application.observe_application_inventory_changes(&device_id, &owner).await
        },
        |application, device_id, _| async move {
            let owner = observer_for(Daemon, "applications.list", APPLICATIONS)?;
            let list = application.list_applications(&device_id, &owner).await?;
            Ok(trail_wire::application_list(&list, CORRELATION, VERSION))
        },
    );
    // A package change can enable a receiver or replace a build while every
    // visible list field stays equal. Invalidate details on that event only.
    topic.refresh_on_signal = |device| device.namespace().platform() == DevicePlatform::Android;
    topic.descriptor()
}

/// `appDataSources` (device, state): the sources of one application. Parameters: `applicationId`.
pub(super) fn app_data_sources(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("appDataSources", move |key| {
        accept_app_data_key(key, &["applicationId"])?;
        Ok(app_data_topic(&application, "appDataSources", |application, device_id, key| async move {
            let request = AppDataListSourcesRequest::new(required_parameter(&key, "applicationId")?)?;
            let owner = app_data_observer("appDataSources")?;
            let sources = application.list_app_data_sources(&device_id, &request, &owner).await?;
            trail_wire::app_data_sources(&sources, CORRELATION, VERSION)
        }))
    })
}

/// `appDataContent` (device, state): the content of one source. Parameters: `applicationId`,
/// `sourceId`.
pub(super) fn app_data_content(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("appDataContent", move |key| {
        accept_app_data_key(key, &["applicationId", "sourceId"])?;
        Ok(app_data_topic(&application, "appDataContent", |application, device_id, key| async move {
            let request = AppDataReadContentRequest::new(
                required_parameter(&key, "applicationId")?,
                required_parameter(&key, "sourceId")?,
            )?;
            let owner = app_data_observer("appDataContent")?;
            let content = application.read_app_data_content(&device_id, &request, &owner).await?;
            trail_wire::app_data_content(&content, CORRELATION, VERSION)
        }))
    })
}

/// `appDataTable` (device, state): one page of one table. Parameters: `applicationId`, `sourceId`,
/// `table`; `offset` (0 when absent), `limit` (the page of the REST route when absent) and
/// `includeInternal` (`true` or `false`).
pub(super) fn app_data_table(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("appDataTable", move |key| {
        accept_app_data_key(key, &["applicationId", "sourceId", "table", "offset", "limit", "includeInternal"])?;
        app_data_table_request(key)?;
        Ok(app_data_topic(&application, "appDataTable", |application, device_id, key| async move {
            let owner = app_data_observer("appDataTable")?;
            let page = application.read_app_data_table(&device_id, &app_data_table_request(&key)?, &owner).await?;
            trail_wire::app_data_table_page(&page, CORRELATION, VERSION)
        }))
    })
}

/// All three are read again when the application's data folder changes and when the device's
/// applications change (an install or removal also moves the iOS container), with a 30 s safety
/// read.
fn app_data_topic<Value, Reading>(
    application: &Arc<DaemonApplication>,
    name: &'static str,
    read: impl Fn(Arc<DaemonApplication>, DeviceId, ObservationKey) -> Reading + Send + Sync + 'static,
) -> SignaledDeviceTopic<Value>
where
    Value: ObservedValue,
    Reading: Future<Output = TrailResult<Value>> + Send + 'static,
{
    let topic = device_topic(
        application,
        name,
        SAFETY_INTERVAL,
        move |application, device_id, key| async move {
            let application_id = required_parameter(&key, "applicationId")?;
            // The content of the open source: a source the platform cannot signal (Android MMKV) adds
            // its own cadence for this observer.
            let source_id = key.parameters.get("sourceId").map(String::as_str).filter(|_| name == "appDataContent");
            application.observe_app_data_changes(&device_id, application_id, source_id, &app_data_observer(name)?).await
        },
        read,
    );
    SignaledDeviceTopic { debounce: Duration::from_millis(300), ..topic }
}

fn app_data_observer(topic: &str) -> TrailResult<SessionOwnerRequest> {
    observer_for(Daemon, &format!("tools.appData.{topic}"), "observation-tools.appData")
}

/// A key without a device, with a parameter the topic does not take or without an application
/// refuses the subscription.
fn accept_app_data_key(key: &ObservationKey, allowed: &[&str]) -> TrailResult<()> {
    device_of(&key.topic, key)?;
    if let Some(unknown) = unknown_parameter(key, allowed) {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            format!("The {} topic does not take {unknown}.", key.topic),
        )
        .detail("field", unknown));
    }
    required_parameter(key, "applicationId").map(drop)
}

fn app_data_table_request(key: &ObservationKey) -> TrailResult<AppDataReadTableRequest> {
    let invalid =
        |name: &str, message: String| TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", name);
    let integer = |name: &str, absent: i64| match key.parameters.get(name) {
        Some(text) => text.parse().map_err(|_| invalid(name, format!("The appDataTable {name} must be an integer."))),
        None => Ok(absent),
    };
    let include_internal = match key.parameters.get("includeInternal").map(String::as_str) {
        None | Some("false") => false,
        Some("true") => true,
        Some(_) => {
            let message = "The appDataTable includeInternal must be true or false.".to_owned();
            return Err(invalid("includeInternal", message));
        }
    };
    AppDataReadTableRequest::new(
        required_parameter(key, "applicationId")?,
        required_parameter(key, "sourceId")?,
        required_parameter(key, "table")?,
        integer("offset", 0)?,
        integer("limit", AppDataLimits::DEFAULT_PAGE_LIMIT)?,
        include_internal,
    )
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;

    fn key(parameters: &[(&str, &str)]) -> ObservationKey {
        let table = [("applicationId", "com.example.app"), ("sourceId", "Documents/a.sqlite"), ("table", "t")];
        let parameters: BTreeMap<String, String> =
            table.iter().chain(parameters).map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect();
        ObservationKey::new("appDataTable", None, parameters)
    }

    #[test]
    fn a_table_page_is_read_from_its_parameters_and_a_malformed_one_names_the_field() {
        let request = app_data_table_request(&key(&[("offset", "50")])).unwrap();
        assert_eq!(request.offset, 50);
        assert_eq!(request.limit, AppDataLimits::DEFAULT_PAGE_LIMIT);
        assert!(!request.include_internal);

        for (name, value) in [("offset", "x"), ("limit", "ten"), ("includeInternal", "yes")] {
            let refused = app_data_table_request(&key(&[(name, value)])).unwrap_err();
            assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
            assert_eq!(refused.detail_value("field"), Some(name));
        }
    }
}
