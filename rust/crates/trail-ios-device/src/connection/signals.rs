//! What the phone pushes, each turned into a "read again" signal: the applications installed, the
//! accessibility settings (and VoiceOver), and the language, region and time zone.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Buffering, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_device::{
    ApplicationInventoryChangeObserving, RegionalSettingsChangeObserving, SystemSettingsChangeObserving,
};
use trail_ios_device_accessibility::IosDeviceVoiceOverObservation;
use trail_ios_device_contracts::{
    IosDeviceChannel, IosDeviceChannelEvent, IosDeviceChannelEventHandler, IosDeviceLogsConnection,
    IosDeviceServiceFailure, IosDeviceServices, IosDeviceServicesJson,
};
use trail_logging::LogValue;

use super::{IosDeviceSessionConnection, LOG};

/// Closes the channel a signal stream holds once its consumer is gone or it finished.
fn close_channel(channel: Arc<dyn IosDeviceChannel>, udid: String, label: &'static str) {
    tokio::spawn(async move {
        if let Err(error) = channel.close().await {
            LOG.debug(
                "physical device signal channel close failed",
                &[
                    ("device", LogValue::id(&udid)),
                    ("label", LogValue::public(label)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
    });
}

fn unavailable(message: &str, reason: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message).detail("reason", reason)
}

/// An open event channel of a physical iPhone as a "read again" signal: every element is one yield
/// (the readers read everything again), the stream finishes with the channel, and dropping it
/// closes the channel.
pub struct IosDeviceChannelSignal;

impl IosDeviceChannelSignal {
    /// `names` filters relayed notifications; `None` signals on every element.
    pub(crate) async fn stream<F, Fut>(
        label: &'static str,
        udid: &str,
        unavailable_reason: &str,
        unavailable_message: &str,
        names: Option<&'static [&'static str]>,
        open: F,
    ) -> TrailResult<EventStream<()>>
    where
        F: FnOnce(IosDeviceChannelEventHandler) -> Fut,
        Fut: Future<Output = Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure>>,
    {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let device = udid.to_owned();
        let events = sender.clone();
        let handler: IosDeviceChannelEventHandler = Arc::new(move |event| match event {
            IosDeviceChannelEvent::Element(data) => {
                if let Some(names) = names {
                    match IosDeviceServicesJson::decode_notification(&data) {
                        Ok(notification) if !names.contains(&notification.name.as_str()) => return,
                        Ok(_) => {}
                        // An unreadable relay still means something may have changed.
                        Err(error) => LOG.debug(
                            "physical device notification unreadable",
                            &[
                                ("device", LogValue::id(&device)),
                                ("error.type", LogValue::error_type(&error)),
                                ("error", LogValue::error(&error)),
                            ],
                        ),
                    }
                }
                events.send(());
            }
            IosDeviceChannelEvent::Ended(failure) => {
                if let Some(failure) = failure {
                    LOG.debug(
                        "physical device signal channel ended with a failure",
                        &[
                            ("device", LogValue::id(&device)),
                            ("label", LogValue::public(label)),
                            ("error.type", LogValue::error_type(&failure)),
                            ("error", LogValue::error(&failure)),
                        ],
                    );
                }
                events.finish();
            }
            IosDeviceChannelEvent::Issue(description) => LOG.debug(
                "physical device signal channel event not understood",
                &[
                    ("device", LogValue::id(&device)),
                    ("label", LogValue::public(label)),
                    ("detail", LogValue::private(description)),
                ],
            ),
        });
        let channel = open(handler).await.map_err(|error| {
            LOG.debug(
                "physical device signal channel could not open",
                &[
                    ("device", LogValue::id(udid)),
                    ("label", LogValue::public(label)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
            unavailable(unavailable_message, unavailable_reason)
        })?;
        let udid = udid.to_owned();
        sender.on_termination(move |_| close_channel(channel, udid, label));
        Ok(stream)
    }
}

/// The application inventory as a push: installd's Darwin notifications.
pub struct IosDeviceApplicationInventorySignals;

impl IosDeviceApplicationInventorySignals {
    /// What installd posts when an app is installed (or updated) and when one is removed.
    pub const NOTIFICATION_NAMES: [&'static str; 2] =
        ["com.apple.mobile.application_installed", "com.apple.mobile.application_uninstalled"];

    pub async fn changes(services: Arc<dyn IosDeviceServices>, udid: &str) -> TrailResult<EventStream<()>> {
        let names: Vec<String> = Self::NOTIFICATION_NAMES.iter().map(|name| (*name).to_owned()).collect();
        IosDeviceChannelSignal::stream(
            "applications",
            udid,
            "application_changes_unavailable",
            "This physical device does not push application changes.",
            Some(&Self::NOTIFICATION_NAMES),
            |events| async move { services.open_notifications(&names, events).await },
        )
        .await
    }
}

/// The accessibility settings as a push: the accessibility cache's Darwin notification.
pub struct IosDeviceSettingsSignals;

impl IosDeviceSettingsSignals {
    pub const NOTIFICATION_NAMES: [&'static str; 1] = ["com.apple.accessibility.cache.app.ax"];

    /// One stream that signals when either does. It finishes with `primary` (the settings channel:
    /// the observer opens it again); `secondary` ending leaves `primary` in charge.
    pub fn merged(mut primary: EventStream<()>, mut secondary: EventStream<()>) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let first = sender.clone();
        let second = sender.clone();
        let relays = (
            OwnedTask::spawn(async move {
                while primary.next().await.is_some() {
                    first.send(());
                }
                first.finish();
            }),
            OwnedTask::spawn(async move {
                while secondary.next().await.is_some() {
                    second.send(());
                }
            }),
        );
        sender.on_termination(move |_| drop(relays));
        stream
    }

    pub async fn changes(services: Arc<dyn IosDeviceServices>, udid: &str) -> TrailResult<EventStream<()>> {
        let names: Vec<String> = Self::NOTIFICATION_NAMES.iter().map(|name| (*name).to_owned()).collect();
        IosDeviceChannelSignal::stream(
            "settings",
            udid,
            "settings_changes_unavailable",
            "This physical device does not push settings changes.",
            None,
            |events| async move { services.open_notifications(&names, events).await },
        )
        .await
    }
}

impl IosDeviceSessionConnection {
    fn signal_services(&self) -> TrailResult<Arc<dyn IosDeviceServices>> {
        IosDeviceLogsConnection::device_services(self)
            .map_err(|error| TrailError::new(TrailErrorCode::CapabilityUnavailable, error.to_string()))
    }
}

#[async_trait]
impl ApplicationInventoryChangeObserving for IosDeviceSessionConnection {
    async fn application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        IosDeviceApplicationInventorySignals::changes(self.signal_services()?, &self.udid).await
    }
}

#[async_trait]
impl SystemSettingsChangeObserving for IosDeviceSessionConnection {
    async fn system_settings_changes(&self) -> TrailResult<EventStream<()>> {
        let voice_over = IosDeviceVoiceOverObservation::attached(self).changes().await;
        let settings = async { IosDeviceSettingsSignals::changes(self.signal_services()?, &self.udid).await };
        match settings.await {
            Ok(settings) => Ok(IosDeviceSettingsSignals::merged(settings, voice_over)),
            Err(error) => {
                // VoiceOver's push does not depend on the settings channel: the `screenReader`
                // topic has no timer on a physical device and must keep it.
                LOG.debug(
                    "settings signal unavailable; VoiceOver push only",
                    &[
                        ("device", LogValue::id(&self.udid)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                Ok(voice_over)
            }
        }
    }
}

/// The device's syslog, filtered in the library, tells when the language, region or time zone
/// changed. The notification proxy relays none of them.
#[async_trait]
impl RegionalSettingsChangeObserving for IosDeviceSessionConnection {
    async fn regional_settings_changes(&self) -> TrailResult<EventStream<()>> {
        let services = self.signal_services()?;
        IosDeviceChannelSignal::stream(
            "regional",
            &self.udid,
            "regional_changes_unavailable",
            "This physical device does not push regional changes.",
            None,
            |events| async move { services.open_regional_watch(events).await },
        )
        .await
    }
}
