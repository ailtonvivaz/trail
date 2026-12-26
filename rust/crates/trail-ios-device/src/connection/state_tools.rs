//! What the device tools borrow from the Session: the device's services, its logs, the signals the
//! crash watch reads on, the touch and key paths, what a change can be restored to, and the
//! accessibility service's restart.

use std::sync::Arc;

use async_trait::async_trait;
use serde::de::DeserializeOwned;
use trail_base::{EventStream, OnDrop, TrailError, TrailErrorCode, TrailErrorDetail, TrailResult, capability_of};
use trail_device::{
    ApplicationInventoryChangeObserving, DeviceLockChangeObserving, DeviceRestoreEntry, DeviceRestoreKey,
    DeviceRestoring, PhysicalDeviceDiagnostic,
};
use trail_ios_device_accessibility::{
    IosDeviceAccessibilityRestartResult, IosDeviceAccessibilityServiceRestart, IosDeviceAccessibilityServiceRestarting,
    IosDeviceVoiceOverObservation,
};
use trail_ios_device_contracts::{
    IosDeviceActivitySignal, IosDeviceCallKind, IosDeviceClipboardRestore, IosDeviceClipboardServices,
    IosDeviceConfigurationActions, IosDeviceConfigurationRestore, IosDeviceConfigurationServices,
    IosDeviceConnectionInputFailure, IosDeviceCrashConnection, IosDeviceExpectedExits, IosDeviceFailureContainment,
    IosDeviceFailureContext, IosDeviceGeneration, IosDeviceGenerationAttachments, IosDeviceInputFailure,
    IosDeviceLocationServices, IosDeviceLogServices, IosDeviceLogsConnection, IosDevicePanelPoint,
    IosDevicePerformanceServices, IosDeviceProcessStartSignal, IosDeviceRegionalServices, IosDeviceRestoreKey,
    IosDeviceServiceFailure, IosDeviceServices, IosDeviceStateToolsConnection, IosDeviceTouchContact,
    IosDeviceTouchPhase, IosDeviceVoiceOverRestore, no_changes,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    NormalizedPoint, ScreenOutputConnection, ScreenReaderKind, ScreenReaderState, ScreenReaderStateConnection,
    ScreenRect,
};

use super::{IosDeviceSessionConnection, LOG, locked};

static RESTORE_LOG: Logger = Logger::new(Area::Ios, "device-restore");

#[async_trait]
impl IosDeviceAccessibilityServiceRestarting for IosDeviceSessionConnection {
    async fn restart_accessibility_service(&self) -> TrailResult<IosDeviceAccessibilityRestartResult> {
        let services = capability_of::<dyn IosDeviceServices, _>(&self.generation);
        let (Some(remote_ax), Some(services)) = (&self.remote_ax, services) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This device connection offers no accessibility service.",
            )
            .detail("deviceId", self.device_id.as_str()));
        };
        let policy = self.session_binding.policy(self.expected_exits.clone());
        let generation = self.generation.clone();
        IosDeviceAccessibilityServiceRestart {
            services,
            remote_ax: remote_ax.clone(),
            clock: self.clock.clone(),
            device_id: self.device_id.clone(),
            confirm: policy.confirm,
            generation_alive: Arc::new(move || generation.is_alive()),
        }
        .restart()
        .await
    }
}

#[async_trait]
impl ScreenReaderStateConnection for IosDeviceSessionConnection {
    async fn screen_reader_state(&self) -> TrailResult<Option<ScreenReaderState>> {
        let Some(enabled) = IosDeviceVoiceOverObservation::attached(self).current().await else {
            // The observation already logged why: unknown, not "no screen reader".
            LOG.debug("VoiceOver state unknown; answering no state", &[("device", LogValue::id(&self.udid))]);
            return Ok(None);
        };
        // A touch from the host does not reach VoiceOver on iOS 26: say so while it is on, so
        // input carries the notice.
        let mut state = ScreenReaderState::new(enabled, ScreenReaderKind::VoiceOver);
        state.touch_reaches_reader = (enabled && !self.voice_over_reads_host_touch).then_some(false);
        Ok(Some(state))
    }
}

impl IosDeviceSessionConnection {
    fn state_services<T: ?Sized + 'static>(&self, name: &str) -> Result<Arc<T>, IosDeviceServiceFailure> {
        capability_of::<T, _>(&self.generation).ok_or_else(|| {
            IosDeviceServiceFailure::Unsupported(format!("This physical device session has no {name} tools."))
        })
    }

    fn shared_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        self.shared_reads.clone().map(|reads| reads as Arc<dyn IosDeviceServices>).ok_or_else(|| {
            IosDeviceServiceFailure::Unsupported("This physical device session has no device tools.".into())
        })
    }

    async fn send_voice_over_frame(
        &self,
        contacts: &[IosDeviceTouchContact],
        was_down: bool,
    ) -> Result<(), IosDeviceInputFailure> {
        match contacts {
            [contact] => {
                let phase = match (was_down, contact.touching) {
                    (false, true) => IosDeviceTouchPhase::Down,
                    (true, true) => IosDeviceTouchPhase::Move,
                    (true, false) => IosDeviceTouchPhase::Up,
                    (false, false) => return Ok(()),
                };
                self.generation.touch(phase, contact.point).await
            }
            _ => self.generation.send_touch_contacts(contacts).await,
        }
    }

    /// Sends one frame of a VoiceOver gesture, sending it once more when the device still holds a
    /// contact an earlier gesture left down.
    async fn deliver_voice_over_frame(
        &self,
        contacts: &[IosDeviceTouchContact],
        was_down: bool,
        touching: bool,
    ) -> Result<(), IosDeviceInputFailure> {
        match self.send_voice_over_frame(contacts, was_down).await {
            Err(IosDeviceInputFailure::Rejected(message))
                if !was_down && touching && message.contains("already down") =>
            {
                // Nothing reached the device by the refused send.
                LOG.debug(
                    "physical device voiceover touch down refused; releasing a stale contact",
                    &[("device", LogValue::id(&self.udid)), ("detail", LogValue::private(&message))],
                );
                release_voice_over_contacts(self.generation.clone(), self.udid.clone(), contacts.to_vec()).await;
                self.send_voice_over_frame(contacts, false).await
            }
            sent => sent,
        }
    }

    async fn read_interface_turn_for_gesture(&self, contact_count: usize) {
        if let Err(error) = self.current_screen_geometry().await {
            LOG.debug(
                "physical device voiceover gesture could not read the interface turn",
                &[
                    ("device", LogValue::id(&self.udid)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
        let turn = locked(&self.interface_turn).clone();
        let held = turn.as_ref().map_or_else(|| "unknown".to_owned(), |turn| format!("{:?}", turn.held));
        let landscape = turn.map_or_else(|| "unknown".to_owned(), |turn| turn.ui_is_landscape.to_string());
        LOG.debug(
            "physical device voiceover gesture turn",
            &[
                ("device", LogValue::id(&self.udid)),
                ("held", LogValue::private(held)),
                ("uiLandscape", LogValue::private(landscape)),
                ("contacts", LogValue::public(contact_count)),
            ],
        );
    }
}

/// Lifts what a failed or cut frame may have left down. Runs in a task of its own, so it happens
/// also when the caller is gone.
fn release_voice_over_contacts(
    generation: Arc<dyn IosDeviceGeneration>,
    udid: String,
    contacts: Vec<IosDeviceTouchContact>,
) -> impl Future<Output = ()> + Send {
    let release = tokio::spawn(async move {
        let released = match contacts.as_slice() {
            [] => return,
            [contact] => generation.touch(IosDeviceTouchPhase::Cancel, contact.point).await,
            _ => {
                let lifted: Vec<_> =
                    contacts.iter().map(|contact| IosDeviceTouchContact { touching: false, ..*contact }).collect();
                generation.send_touch_contacts(&lifted).await
            }
        };
        if let Err(error) = released {
            LOG.debug(
                "physical device voiceover contact release after a failed frame failed",
                &[
                    ("device", LogValue::id(&udid)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
        }
    });
    async move {
        if let Err(error) = release.await {
            LOG.debug("physical device contact release task failed", &[("error", LogValue::error(&error))]);
        }
    }
}

#[async_trait]
impl IosDeviceStateToolsConnection for IosDeviceSessionConnection {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        self.shared_services()
    }

    fn location_services(&self) -> Result<Arc<dyn IosDeviceLocationServices>, IosDeviceServiceFailure> {
        self.state_services("location")
    }

    fn clipboard_services(&self) -> Result<Arc<dyn IosDeviceClipboardServices>, IosDeviceServiceFailure> {
        self.state_services("clipboard")
    }

    fn configuration_services(&self) -> Result<Arc<dyn IosDeviceConfigurationServices>, IosDeviceServiceFailure> {
        self.state_services("settings")
    }

    fn performance_services(&self) -> Result<Arc<dyn IosDevicePerformanceServices>, IosDeviceServiceFailure> {
        self.state_services("performance")
    }

    fn regional_services(&self) -> Result<Arc<dyn IosDeviceRegionalServices>, IosDeviceServiceFailure> {
        self.state_services("regional")
    }

    fn log_services(&self) -> Result<Arc<dyn IosDeviceLogServices>, IosDeviceServiceFailure> {
        capability_of::<dyn IosDeviceLogServices, _>(&self.generation).ok_or_else(|| {
            IosDeviceServiceFailure::Unsupported("This physical device session has no log tools.".into())
        })
    }

    async fn send_touch_contacts(
        &self,
        contacts: &[IosDeviceTouchContact],
    ) -> Result<(), IosDeviceConnectionInputFailure> {
        self.admit_input().map_err(IosDeviceConnectionInputFailure::Trail)?;
        let lifts = !contacts.is_empty() && contacts.iter().all(|contact| !contact.touching);
        let _activity = OnDrop::new(move || {
            if lifts {
                self.activity.fire();
            }
        });
        let touching = contacts.iter().any(|contact| contact.touching);
        let was_down = std::mem::replace(&mut *locked(&self.voice_over_gesture_down), touching);
        if !was_down && touching {
            self.read_interface_turn_for_gesture(contacts.len()).await;
        }
        let maximum = f64::from(IosDevicePanelPoint::MAXIMUM);
        let mut panel = Vec::with_capacity(contacts.len());
        for contact in contacts {
            let point =
                NormalizedPoint::new(f64::from(contact.point.x) / maximum, f64::from(contact.point.y) / maximum)
                    .map_err(IosDeviceConnectionInputFailure::Trail)?;
            panel.push(IosDeviceTouchContact {
                point: IosDevicePanelPoint::normalized(self.panel_point(point)),
                ..*contact
            });
        }
        // The device's contact state is unknown after a failed or abandoned frame: the next
        // gesture starts with a fresh down, and what the frame may have left down, a lift
        // included, is released, so a refused or cut gesture never leaves the contact stuck.
        let cut = OnDrop::new(|| {
            *locked(&self.voice_over_gesture_down) = false;
            if was_down || touching {
                drop(release_voice_over_contacts(self.generation.clone(), self.udid.clone(), panel.clone()));
            }
        });
        let sent = self.deliver_voice_over_frame(&panel, was_down, touching).await;
        cut.disarm();
        let Err(failure) = sent else { return Ok(()) };
        *locked(&self.voice_over_gesture_down) = false;
        if !matches!(failure, IosDeviceInputFailure::TunnelLost(_)) && (was_down || touching) {
            release_voice_over_contacts(self.generation.clone(), self.udid.clone(), panel.clone()).await;
        }
        let context = [TrailErrorDetail::new("contactCount", contacts.len().to_string())];
        Err(IosDeviceConnectionInputFailure::Trail(self.input_failure(failure, 0, &context)))
    }

    async fn send_key_chord(&self, usages: &[u16]) -> Result<(), IosDeviceConnectionInputFailure> {
        self.admit_input().map_err(IosDeviceConnectionInputFailure::Trail)?;
        let _activity = OnDrop::new(|| self.activity.fire());
        self.generation.key_chord(usages).await.map_err(|failure| {
            let context = [TrailErrorDetail::new("keyCount", usages.len().to_string())];
            IosDeviceConnectionInputFailure::Trail(self.input_failure(failure, 0, &context))
        })
    }

    fn voice_over_reads_host_touch(&self) -> bool {
        self.voice_over_reads_host_touch
    }

    async fn screen_viewport_in_points(&self) -> Option<ScreenRect> {
        match self.screen_geometry().await {
            Ok(geometry) => {
                let grid = *locked(&self.ui_grid);
                Some(grid.and_then(|grid| grid.viewport_for(&geometry)).unwrap_or(geometry.viewport_in_screen_points))
            }
            Err(error) => {
                LOG.debug(
                    "physical device screen viewport not readable",
                    &[
                        ("device", LogValue::id(&self.udid)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                );
                None
            }
        }
    }

    fn offered_services(&self) -> Vec<String> {
        self.info.services.clone()
    }

    fn attachments(&self) -> Arc<IosDeviceGenerationAttachments> {
        self.attachments.clone()
    }

    fn udid(&self) -> String {
        self.udid.clone()
    }
}

#[async_trait]
impl IosDeviceLogsConnection for IosDeviceSessionConnection {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        self.shared_services()
    }

    fn log_services(&self) -> Result<Arc<dyn IosDeviceLogServices>, IosDeviceServiceFailure> {
        IosDeviceStateToolsConnection::log_services(self)
    }

    fn activity(&self) -> Arc<IosDeviceActivitySignal> {
        self.activity.clone()
    }

    async fn selected_application_id(&self) -> Option<String> {
        self.session_binding.selected_application_id().await
    }

    fn attachments(&self) -> Arc<IosDeviceGenerationAttachments> {
        self.attachments.clone()
    }
}

#[async_trait]
impl IosDeviceCrashConnection for IosDeviceSessionConnection {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        self.shared_services()
    }

    fn expected_exits(&self) -> Arc<IosDeviceExpectedExits> {
        self.expected_exits.clone()
    }

    fn process_starts(&self) -> Arc<IosDeviceProcessStartSignal> {
        self.process_starts.clone()
    }

    fn application_process_changes(&self) -> EventStream<()> {
        self.shared_reads.as_ref().map_or_else(no_changes, |reads| reads.application_process_changes())
    }

    fn selected_application_changes(&self) -> EventStream<()> {
        self.session_binding.selection_changes()
    }

    async fn selected_application_id(&self) -> Option<String> {
        self.session_binding.selected_application_id().await
    }

    async fn device_lock_changes(&self) -> TrailResult<EventStream<()>> {
        DeviceLockChangeObserving::device_lock_changes(self).await
    }

    async fn application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        ApplicationInventoryChangeObserving::application_inventory_changes(self).await
    }
}

#[async_trait]
impl DeviceRestoring for IosDeviceSessionConnection {
    async fn restore(&self, entry: &DeviceRestoreEntry) -> TrailResult<()> {
        IosDeviceStateRestorer::apply(entry, self, &|failure| {
            IosDeviceFailureContainment::trail_error(
                &failure,
                IosDeviceCallKind::Change,
                &self.device_id,
                true,
                IosDeviceFailureContext::Other,
                PhysicalDeviceDiagnostic::OsVersionUnsupported,
                &[],
                None,
            )
        })
        .await
        .inspect_err(|error| {
            // The coordinator keeps the entry and logs; this adds which kind failed, never the
            // saved value.
            RESTORE_LOG.debug(
                "a restore entry could not be applied",
                &[
                    ("key", LogValue::private(entry.key.as_str())),
                    ("error.type", LogValue::error_type(error)),
                    ("error", LogValue::error(error)),
                ],
            );
        })
    }
}

/// Puts back what a restore entry saved.
pub struct IosDeviceStateRestorer;

impl IosDeviceStateRestorer {
    /// `failed` words what the device's services answered.
    pub async fn apply<C>(
        entry: &DeviceRestoreEntry,
        connection: &C,
        failed: &(dyn Fn(IosDeviceServiceFailure) -> TrailError + Send + Sync),
    ) -> TrailResult<()>
    where
        C: IosDeviceStateToolsConnection,
    {
        if entry.key == DeviceRestoreKey::CLIPBOARD_TEXT {
            let original: IosDeviceClipboardRestore = decode(entry)?;
            let clipboard = connection.clipboard_services().map_err(failed)?;
            clipboard.write_clipboard_text(original.text.as_deref().unwrap_or("")).await.map_err(failed)
        } else if entry.key == DeviceRestoreKey::LOCATION_SIMULATION {
            let location = connection.location_services().map_err(failed)?;
            location.clear_simulated_location().await.map_err(failed)
        } else if entry.key == DeviceRestoreKey::SCREEN_READER_VOICE_OVER {
            let original: IosDeviceVoiceOverRestore = decode(entry)?;
            let services = connection.device_services().map_err(failed)?;
            IosDeviceConfigurationActions::set_voice_over(original.enabled, &services).await.map_err(failed)?;
            IosDeviceVoiceOverObservation::attached(connection).record(original.enabled);
            Ok(())
        } else if entry.key.accessibility_setting().is_some() {
            let original: IosDeviceConfigurationRestore = decode(entry)?;
            let configuration = connection.configuration_services().map_err(failed)?;
            configuration.apply_setting(original.setting, &original.value_json).await.map_err(failed)
        } else {
            Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "This physical device cannot undo that change.")
                .detail("restoreKey", entry.key.as_str()))
        }
    }
}

fn decode<T: DeserializeOwned>(entry: &DeviceRestoreEntry) -> TrailResult<T> {
    serde_json::from_slice(&entry.original).map_err(|error| {
        TrailError::new(TrailErrorCode::Internal, format!("The saved value of this change is unreadable: {error}"))
    })
}
