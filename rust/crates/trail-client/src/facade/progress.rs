//! The stages of a device lifecycle operation.

use std::pin::pin;

use futures_util::future::{Either, select};
use trail_client_models::{DeviceDescriptor, DeviceList, DeviceObservedState, SessionReadiness};
use trail_logging::{Area, LogValue, Logger};

use super::mapped;
use crate::{TrailClient, TrailObservationTopic, TrailObserved, TrailProgress};

static LOG: Logger = Logger::new(Area::Client, "progress");

impl TrailClient {
    /// Runs a device lifecycle operation as a progress stage and, while it runs, names the device's
    /// state as the daemon observes it. Without a progress reporter it only runs the operation.
    pub(crate) async fn with_device_progress<F: Future>(
        &self,
        stage: &str,
        changing: &'static str,
        device_id: &str,
        operation: F,
    ) -> F::Output {
        TrailProgress::stage(stage, None, async {
            if TrailProgress::reporter().is_none() {
                return operation.await;
            }
            // Both run in this task, so the follower names the stage of this operation and ends with it.
            let follower = self.report_device_state(device_id, changing);
            match select(pin!(operation), pin!(follower)).await {
                Either::Left((value, _)) => value,
                Either::Right(((), operation)) => operation.await,
            }
        })
        .await
    }

    async fn report_device_state(&self, device_id: &str, changing: &str) {
        let mut devices = self.observe(TrailObservationTopic::devices());
        while let Some(observed) = devices.next().await {
            match observed {
                Ok(TrailObserved::Value { value, .. }) => match mapped::<DeviceList, _>(value) {
                    Ok(list) => note(&list, device_id, changing).await,
                    Err(error) => LOG.debug(
                        "A device list of the progress observation was unreadable.",
                        &[("error.type", LogValue::public(error.code.as_str()))],
                    ),
                },
                Ok(_) => {}
                Err(error) => {
                    LOG.debug(
                        "Device progress observation ended early; the stage stays generic.",
                        &[("error.type", LogValue::public(error.code.as_str()))],
                    );
                    return;
                }
            }
        }
    }
}

async fn note(list: &DeviceList, device_id: &str, changing: &str) {
    let stage = list
        .devices
        .iter()
        .find(|device| device.device_id == device_id)
        .and_then(|device| device_stage(device, changing));
    if let Some(stage) = stage {
        TrailProgress::note(stage).await;
    }
}

fn device_stage<'a>(device: &DeviceDescriptor, changing: &'a str) -> Option<&'a str> {
    match device.observed_state {
        DeviceObservedState::Transitioning => Some(changing),
        DeviceObservedState::Started => Some(match device.session_readiness {
            SessionReadiness::Probing => "Connecting to the device",
            SessionReadiness::Ready => "The device is ready",
            SessionReadiness::NotProbed | SessionReadiness::Failed => "The device is running",
        }),
        DeviceObservedState::Stopped | DeviceObservedState::Unavailable | DeviceObservedState::Unknown => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_devices_observed_state_names_the_lifecycle_stage() {
        let changing = "The device is booting";
        let stage = |state, readiness| {
            let device = DeviceDescriptor { observed_state: state, session_readiness: readiness, ..descriptor() };
            device_stage(&device, changing)
        };
        use DeviceObservedState::{Started, Stopped, Transitioning};
        assert_eq!(stage(Transitioning, SessionReadiness::NotProbed), Some(changing));
        assert_eq!(stage(Started, SessionReadiness::Probing), Some("Connecting to the device"));
        assert_eq!(stage(Started, SessionReadiness::Ready), Some("The device is ready"));
        assert_eq!(stage(Started, SessionReadiness::NotProbed), Some("The device is running"));
        assert_eq!(stage(Stopped, SessionReadiness::NotProbed), None);
    }

    fn descriptor() -> DeviceDescriptor {
        let wire: trail_api::DeviceDescriptor = serde_json::from_value(serde_json::json!({
            "deviceId": "device",
            "reference": "ios-1",
            "platform": "ios",
            "environment": "simulator",
            "name": "iPhone",
            "runtime": "iOS",
            "observedState": "started",
            "sessionReadiness": "notProbed",
            "observedMonotonicNanoseconds": 1,
        }))
        .unwrap();
        DeviceDescriptor::try_from(wire).unwrap()
    }
}
