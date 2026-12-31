//! Opening a Session: one tunnel generation over the first transport that answers.

use std::sync::Arc;
use std::time::Duration;

use futures_util::FutureExt as _;
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_device::{DeviceDescriptor, DeviceObservedState, DeviceTransport, PhysicalDeviceDiagnostic};
use trail_ios_device_contracts::{
    IosDeviceDisplayGeometry, IosDeviceGeneration, IosDeviceGenerationEvent, IosDeviceGenerationEventHandler,
    IosDeviceGenerationFailure, IosDeviceMediaFailure, IosDeviceMediaMarker, IosDeviceSlowLinkTracker, IosDeviceStream,
    PhysicalDeviceMirroring,
};
use trail_ios_device_stream::{
    IosDeviceCmioScreenStream, IosDeviceCmioStreamOpener, IosDeviceScreenGeometryReader, IosDeviceScreenStreamHub,
    IosDeviceScreenStreamHubOptions,
};
use trail_ios_frame::IosDeviceFrameResolving;
use trail_ios_shared::IosSignalBroadcast;
use trail_logging::LogValue;
use trail_runtime::{DeviceSessionConnection, GenerationToken, SessionSetupFailure};

use super::{IosDeviceAdapter, LiveGeneration, PhysicalDeviceVoiceOver, SESSION_LOG, locked};
use crate::connection::{IosDeviceSessionConnection, IosDeviceSessionParts};

const CMIO_READY_TIMEOUT: Duration = Duration::from_secs(2);
const USB_RECHECK_MARGIN: Duration = Duration::from_millis(250);

fn not_ready(device_id: &DeviceId, message: &str, reason: &str) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, message)
        .retryable(true)
        .detail("deviceId", device_id.as_str())
        .detail("reason", reason)
}

fn open_error(failure: &IosDeviceGenerationFailure, device_id: &DeviceId) -> TrailError {
    match failure {
        IosDeviceGenerationFailure::Untrusted(_) => not_ready(
            device_id,
            "The physical device does not trust this computer. Ask the user to unlock it and tap Trust, then retry.",
            PhysicalDeviceDiagnostic::DeviceUntrusted.as_str(),
        ),
        IosDeviceGenerationFailure::Locked(_) => not_ready(
            device_id,
            "The physical device refused the session because it is locked. Ask the user to unlock it, then retry. \
             Trail never unlocks a device.",
            PhysicalDeviceDiagnostic::RequiresUnlock.as_str(),
        ),
        IosDeviceGenerationFailure::NotFound(_) | IosDeviceGenerationFailure::Unavailable(_) => not_ready(
            device_id,
            "The physical device could not be reached. Check the cable or the network, then retry.",
            PhysicalDeviceDiagnostic::DeviceDisconnected.as_str(),
        ),
        IosDeviceGenerationFailure::Other(_) => not_ready(
            device_id,
            "The session with the physical device could not be opened. Retry; if it keeps failing, reconnect the \
             device.",
            "session_open_failed",
        ),
    }
}

fn setup_failure(error: TrailError) -> SessionSetupFailure {
    SessionSetupFailure { error, resource_absence_proven: true }
}

/// The major version of a runtime such as `iOS 27.3`.
fn major_version(runtime: &str) -> Option<i64> {
    runtime.split_whitespace().last()?.split('.').next()?.parse().ok()
}

fn uses_cmio(major: Option<i64>) -> bool {
    major.is_some_and(|major| major <= PhysicalDeviceMirroring::LAST_CORE_MEDIA_IO_MAJOR_VERSION)
}

impl IosDeviceAdapter {
    /// Discovery only: listing the Mac's sound outputs must never start a USB stream.
    pub fn routes_sound_to_host(device: &DeviceDescriptor) -> bool {
        device.device_id.namespace() == trail_base::DeviceNamespace::IosDevice
            && uses_cmio(major_version(&device.runtime))
            && device.physical_connection.as_ref().is_some_and(|link| link.active_transport == DeviceTransport::Usb)
    }
}

/// What [`IosDeviceAdapter::register`] makes a Session of.
struct Opened {
    generation: Arc<dyn IosDeviceGeneration>,
    device_id: DeviceId,
    device_name: String,
    os_major_version: Option<i64>,
    session_id: String,
    usb_failed_at_open: bool,
    lock_signals: Arc<IosSignalBroadcast>,
    device_frame_resolver: Option<Arc<dyn IosDeviceFrameResolving>>,
}

impl IosDeviceAdapter {
    pub(super) async fn open_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        let device_id = device.device_id.clone();
        if device_id.namespace() != trail_base::DeviceNamespace::IosDevice {
            return Err(setup_failure(Self::not_found(&device_id)));
        }
        if device.observed_state != DeviceObservedState::Started {
            let reason = device
                .diagnostic
                .as_ref()
                .map_or(PhysicalDeviceDiagnostic::DeviceDisconnected.as_str(), |diagnostic| &diagnostic.code);
            return Err(setup_failure(not_ready(
                &device_id,
                "The physical device is not ready for a Session.",
                reason,
            )));
        }
        let udid = device_id.native_identifier().to_owned();
        let known = self.parts.presence.current_devices().await.map_err(|error| {
            SESSION_LOG.debug(
                "usbmuxd could not be read to open a session",
                &[
                    ("device", LogValue::id(&udid)),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
            setup_failure(open_error(&IosDeviceGenerationFailure::Unavailable("usbmuxd".into()), &device_id))
        })?;
        // USB first: the tunnel is faster and does not depend on the network (DeviceTransport
        // order).
        let transports =
            known.into_iter().find(|present| present.udid == udid).map_or_else(Vec::new, |present| present.transports);

        let lock_signals = Arc::new(IosSignalBroadcast::new());
        let events: IosDeviceGenerationEventHandler = {
            let (lock_signals, session_changes, udid) =
                (lock_signals.clone(), self.session_changes.clone(), udid.clone());
            Arc::new(move |event| match event {
                IosDeviceGenerationEvent::LockChanged => lock_signals.signal(),
                IosDeviceGenerationEvent::TunnelLost => session_changes.signal(),
                IosDeviceGenerationEvent::Issue(detail) => SESSION_LOG.debug(
                    "physical device generation: best-effort step failed",
                    &[("device", LogValue::id(&udid)), ("detail", LogValue::private(&detail))],
                ),
            })
        };

        let os_major_version = major_version(&device.runtime);
        if os_major_version.is_none() {
            // The mirror (CMIO) and VoiceOver host touch choices then fall back to iOS 27+
            // behavior.
            SESSION_LOG.debug(
                "physical device iOS version unreadable; assuming iOS 27+ behavior",
                &[("device", LogValue::id(&udid)), ("runtime", LogValue::private(&device.runtime))],
            );
        }
        let mut last_failure = None;
        for &transport in &transports {
            match self.parts.generations.open(&udid, transport, events.clone()).await {
                Ok(generation) => {
                    // Which transport carries the Session: a cable pulled reopens over Wi-Fi.
                    SESSION_LOG.info(
                        "physical device generation opened",
                        &[
                            ("device", LogValue::id(&udid)),
                            ("transport", LogValue::public(transport.as_str())),
                            ("rsdPort", LogValue::public(generation.info().rsd_port)),
                        ],
                    );
                    return Ok(self.register(Opened {
                        generation,
                        device_name: device.name.clone(),
                        os_major_version,
                        session_id: token.session_id.clone(),
                        usb_failed_at_open: transport == DeviceTransport::Network
                            && transports.contains(&DeviceTransport::Usb),
                        lock_signals,
                        device_frame_resolver: self
                            .device_frames
                            .frame(device)
                            .map(|frame| frame.resolver.clone() as Arc<dyn IosDeviceFrameResolving>),
                        device_id,
                    }));
                }
                Err(failure) => {
                    SESSION_LOG.debug(
                        "physical device generation did not open",
                        &[
                            ("device", LogValue::id(&udid)),
                            ("transport", LogValue::public(transport.as_str())),
                            ("failure", LogValue::private(failure.message())),
                        ],
                    );
                    // The device refuses whatever the transport: the user must act first.
                    if matches!(
                        failure,
                        IosDeviceGenerationFailure::Untrusted(_) | IosDeviceGenerationFailure::Locked(_)
                    ) {
                        self.forget_usable_answer(&udid);
                        return Err(setup_failure(open_error(&failure, &device_id)));
                    }
                    last_failure = Some(failure);
                }
            }
        }
        let failure = last_failure.unwrap_or_else(|| {
            IosDeviceGenerationFailure::NotFound("The device is not reachable over any transport.".into())
        });
        Err(setup_failure(open_error(&failure, &device_id)))
    }

    fn register(&self, opened: Opened) -> Arc<IosDeviceSessionConnection> {
        let Opened {
            generation,
            device_id,
            device_name,
            os_major_version,
            session_id,
            usb_failed_at_open,
            lock_signals,
            device_frame_resolver,
        } = opened;
        let changes = self.session_changes.clone();
        let slow_link =
            Arc::new(IosDeviceSlowLinkTracker::new(self.parts.slow_link_threshold, Arc::new(move || changes.signal())));
        locked(&self.live).insert(
            device_id.clone(),
            LiveGeneration {
                session_id: session_id.clone(),
                generation: generation.clone(),
                slow_link: slow_link.clone(),
                usb_failed_at_open,
            },
        );
        self.session_changes.signal();
        let udid = device_id.native_identifier().to_owned();
        let uses_cmio = uses_cmio(os_major_version);
        let marker = Arc::new(IosDeviceMediaMarker::new(self.parts.media_marker_directory.as_deref(), &udid));
        let screen_geometry: IosDeviceScreenGeometryReader = {
            let (generation, device_id) = (generation.clone(), device_id.clone());
            Arc::new(move || {
                let (generation, device_id) = (generation.clone(), device_id.clone());
                Box::pin(async move { IosDeviceDisplayGeometry::resolve(generation.as_ref(), &device_id).await })
            })
        };
        let screen_stream = IosDeviceScreenStreamHub::new(
            generation.clone(),
            device_id.clone(),
            marker,
            screen_geometry,
            IosDeviceScreenStreamHubOptions {
                clock: self.parts.clock.clone(),
                cmio_monitor: self.parts.cmio_monitor.clone(),
                cmio_stream_opener: uses_cmio.then(|| self.cmio_opener(&udid, device_name, generation.clone())),
                ..IosDeviceScreenStreamHubOptions::default()
            },
        );
        let adapter = self.this.clone();
        let closed_id = device_id.clone();
        let mut parts = IosDeviceSessionParts::new(device_id, udid, generation, lock_signals, screen_stream);
        parts.clock = self.parts.clock.clone();
        parts.on_shutdown = Box::new(move || {
            let Some(adapter) = adapter.upgrade() else { return };
            let removed = {
                let mut live = locked(&adapter.live);
                let current = live.get(&closed_id).is_some_and(|live| live.session_id == session_id);
                if current {
                    live.remove(&closed_id);
                }
                current
            };
            if removed {
                adapter.session_changes.signal();
            }
        });
        parts.device_frame_resolver = device_frame_resolver;
        parts.slow_link = Some(slow_link);
        parts.supports_command_rotation = !uses_cmio;
        parts.voice_over_reads_host_touch =
            os_major_version.is_none_or(|major| major >= PhysicalDeviceVoiceOver::FIRST_HOST_TOUCH_MAJOR_VERSION);
        parts.host_installer = self.parts.host_installer.clone();
        parts.sounds = self.parts.sounds.clone();
        IosDeviceSessionConnection::new(parts)
    }

    /// The USB screen capture of iOS 26 and earlier.
    fn cmio_opener(
        &self,
        udid: &str,
        device_name: String,
        generation: Arc<dyn IosDeviceGeneration>,
    ) -> IosDeviceCmioStreamOpener {
        let udid = udid.to_owned();
        let presence = self.parts.presence.clone();
        let session_changes = self.session_changes.clone();
        Arc::new(move |events| {
            let (udid, device_name, generation) = (udid.clone(), device_name.clone(), generation.clone());
            let (presence, session_changes) = (presence.clone(), session_changes.clone());
            async move {
                let transition = {
                    let udid = udid.clone();
                    Arc::new(move |window: Duration| {
                        presence.expect_usb_reenumeration(&udid, window);
                        // The power watch skips a device while the window is open; a signal when it
                        // closes makes it look again, so a cable pulled inside the window still
                        // ends the Session.
                        let session_changes = session_changes.clone();
                        tokio::spawn(async move {
                            tokio::time::sleep(window + USB_RECHECK_MARGIN).await;
                            session_changes.signal();
                        });
                    })
                };
                let stream = IosDeviceCmioScreenStream::open(&udid, &device_name, transition, events).await?;
                if stream.wait_until_ready(|| generation.is_alive(), CMIO_READY_TIMEOUT).await {
                    return Ok(stream as Arc<dyn IosDeviceStream>);
                }
                if let Err(error) = stream.close().await {
                    SESSION_LOG.debug(
                        "CMIO stream close during USB reconfiguration failed",
                        &[
                            ("device", LogValue::id(&udid)),
                            ("error.type", LogValue::error_type(&error)),
                            ("error", LogValue::error(&error)),
                        ],
                    );
                }
                Err(IosDeviceMediaFailure::UsbReconfiguration(
                    "The device's USB screen capture mode is initializing.".into(),
                ))
            }
            .boxed()
        })
    }
}
