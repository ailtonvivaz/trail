//! One Session generation: its Runner, its mirror and what undoes them.

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_android::log::{DEVICE, RUNNER};
use trail_android::{
    AndroidApplicationContextProvider, AndroidApplicationProvider, AndroidDisplayGeometryReader,
    AndroidScreenshotCapturer, AndroidSubprocessApplicationContextEventStreamOpener, AndroidTalkBackRestoreFiles,
    display_read_error,
};
use trail_android_runner::{
    AndroidRunnerLaunchContext, AndroidRunnerLaunchError, AndroidRunnerLauncher, AndroidRunnerLauncherParts,
    AndroidRunnerRecovery, AndroidRunnerSessionCleanup, AndroidRunnerTeardown, AndroidRunnerUserStorageState,
};
use trail_android_stream::{
    AndroidScrcpyArtifactProvider, AndroidScrcpyLaunchConfiguration, AndroidScrcpyScreenStreamDependencies,
    AndroidScrcpyScreenStreamSource, AndroidScreenStreamHub, AndroidScreenStreamHubbing,
    AndroidScreenshotVisualSampler, AndroidVisualScreenshotCapturing, adb_process_factory, adb_tunnel_factory,
};
use trail_base::{
    DeviceId, DeviceNamespace, OnDrop, OwnedTask, TrailError, TrailErrorCode, TrailResult, monotonic_deadline,
};
use trail_device::{DeviceDescriptor, DeviceObservedState};
use trail_logging::LogValue;
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, PlatformScreenshot, ScreenGeometry, SessionSetupFailure,
    SessionTeardownReport,
};
use trail_session::RuntimePolicy;

use super::{AndroidDeviceAdapter, AndroidDeviceRunnerSetup, observation_of};
use crate::android_interface_rotation::AndroidInterfaceRotation;
use crate::{
    AndroidDeviceSessionConnection, AndroidDeviceSessionConnectionParts, AndroidPhysicalRoute, AndroidRotationJournal,
};

/// What a Session setup has started so far, for its rollback.
#[derive(Default)]
struct SetupProgress {
    cleanup: Option<Arc<AndroidRunnerSessionCleanup>>,
    reserved: bool,
    bound: bool,
}

/// The screenshots the mirror's visual samples are taken from.
struct VisualScreenshots(AndroidScreenshotCapturer);

#[async_trait]
impl AndroidVisualScreenshotCapturing for VisualScreenshots {
    async fn capture(
        &self,
        adb_path: &Path,
        serial: &str,
        runner_geometry: ScreenGeometry,
        timeout: Duration,
    ) -> TrailResult<PlatformScreenshot> {
        self.0.capture(adb_path, serial, &runner_geometry, timeout, true, None).await
    }
}

fn refused(error: TrailError) -> SessionSetupFailure {
    SessionSetupFailure { error, resource_absence_proven: true }
}

fn stale(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::SessionStale, message)
}

impl AndroidDeviceAdapter {
    pub(super) async fn create(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        let Some(setup) = &self.runner_setup else {
            return Err(refused(
                TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "Sessions on a physical Android device need adb and the Trail Helper.",
                )
                .detail("deviceId", device.device_id.as_str()),
            ));
        };
        if device.device_id != token.device_id || token.device_id.namespace() != DeviceNamespace::AndroidDevice {
            return Err(refused(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Session token does not match the Android device.",
            )));
        }
        let ready = device.observed_state == DeviceObservedState::Started
            && device.boot_identity.as_ref() == Some(&token.boot_identity);
        let route = if ready { self.usable_route(&device.device_id, token.boot_identity.as_str()) } else { None };
        let Some(route) = route else {
            return Err(refused(
                TrailError::new(TrailErrorCode::DeviceNotReady, "The Android device is not ready for a Session.")
                    .retryable(true)
                    .detail("deviceId", device.device_id.as_str()),
            ));
        };

        let mut progress = SetupProgress::default();
        let error = match self.set_up_session(setup, &route, token, policy, &mut progress).await {
            Ok(connection) => return Ok(connection),
            Err(error) => error,
        };
        let report = self.rollback(&progress, token).await;
        Err(match error {
            AndroidRunnerLaunchError::Setup(failure) => SessionSetupFailure {
                error: failure.error,
                resource_absence_proven: failure.resource_absence_proven && report.resource_absence_proven,
            },
            error => SessionSetupFailure {
                error: AndroidRunnerLauncher::map_setup_error(&error),
                resource_absence_proven: report.resource_absence_proven,
            },
        })
    }

    async fn set_up_session(
        &self,
        setup: &AndroidDeviceRunnerSetup,
        route: &AndroidPhysicalRoute,
        token: &GenerationToken,
        policy: &RuntimePolicy,
        progress: &mut SetupProgress,
    ) -> Result<Arc<dyn DeviceSessionConnection>, AndroidRunnerLaunchError> {
        let device_id = &token.device_id;
        let (adb_path, serial) = (&setup.adb_path, &route.adb_serial);
        self.state.reserve_recovering(token, Some(serial.clone())).await?;
        progress.reserved = true;
        self.forget_install_if_returned(device_id, serial).await;
        let rotation = Self::rotation_journal(setup, device_id, route);
        self.restore_rotation_left(setup, device_id, rotation.as_ref()).await;

        let cleanup = Arc::new(AndroidRunnerSessionCleanup::new(
            adb_path,
            serial,
            token.clone(),
            self.process_supervisor.clone(),
            self.state.clone(),
            Duration::from_nanos(policy.resource_cleanup_deadline_nanoseconds),
        ));
        progress.cleanup = Some(cleanup.clone());
        if !self.attach_undo(&cleanup, token, serial) {
            return Err(stale("The Android Runner generation became stale during setup.").into());
        }
        self.bind_generation(device_id, route.clone());
        progress.bound = true;

        let stream_hub = match &setup.scrcpy_cache_directory {
            Some(cache_directory) => Some(self.make_stream_hub(adb_path, serial, cache_directory, policy)?),
            None => None,
        };
        if let Some(stream_hub) = &stream_hub
            && !cleanup.attach_stream_hub(stream_hub.clone())
        {
            stream_hub.shutdown().await;
            return Err(stale("The Android screen stream became stale during Session setup.").into());
        }

        let launch = AndroidRunnerLaunchContext {
            device_id: device_id.clone(),
            token: token.clone(),
            boot_identity: token.boot_identity.as_str().to_owned(),
            policy: *policy,
            adb_path: adb_path.clone(),
            initial_serial: serial.clone(),
            cleanup: cleanup.clone(),
            launch_identity: None,
        };
        // Right after a boot, Android does not start the Runner until the first unlock.
        let storage = AndroidRunnerLauncher::user_storage_state(adb_path, serial, &self.command_runner).await;
        let runner = if storage == AndroidRunnerUserStorageState::Locked {
            None
        } else {
            Some(self.runner_launcher(setup, route).launch(&launch).await?)
        };
        // No curated `adb reverse` here, unlike the emulator: on a phone each rule opens a port of
        // this computer to every app on it. The React Native app's own port is reversed on demand.

        let mut parts = AndroidDeviceSessionConnectionParts::new(
            cleanup.clone(),
            adb_path,
            serial,
            self.command_runner.clone(),
            Arc::new(
                AndroidApplicationProvider::new(adb_path, serial, Some(device_id.clone()), self.command_runner.clone())
                    .reversing_application_dev_server(true),
            ),
            AndroidApplicationContextProvider::with_sources(
                serial,
                adb_path,
                self.command_runner.clone(),
                Arc::new(AndroidSubprocessApplicationContextEventStreamOpener::default()),
                self.clock.clone(),
                token.ordinal,
            ),
            Duration::from_nanos(policy.connection_deadline_nanoseconds),
            device_id.clone(),
            self.clock.clone(),
        );
        parts.rotation = rotation;
        parts.boot_identity = token.boot_identity.as_str().to_owned();
        parts.shell_runner = self.device_shell.clone();
        parts.sounds = self.sounds.clone();
        parts.scrcpy_artifact_provider =
            setup.scrcpy_cache_directory.as_deref().map(|directory| self.scrcpy_artifact_provider(directory));
        parts.stream_hub = stream_hub.map(|stream_hub| stream_hub as Arc<dyn AndroidScreenStreamHubbing>);
        parts.route_lost = {
            let (this, device_id, route) = (self.this.clone(), device_id.clone(), route.clone());
            Arc::new(move || {
                let (this, device_id, route) = (this.clone(), device_id.clone(), route.clone());
                Box::pin(async move {
                    match this.upgrade() {
                        Some(adapter) => adapter.generation_route_lost(&device_id, &route).await,
                        None => false,
                    }
                })
            })
        };
        let connection = AndroidDeviceSessionConnection::new(parts);
        if !self.state.publish(connection.clone(), token) {
            let report = connection.shutdown().await;
            return Err(SessionSetupFailure {
                error: stale("The Android Runner generation became stale before publication."),
                resource_absence_proven: report.resource_absence_proven,
            }
            .into());
        }
        progress.reserved = false;
        if let Some(data_directory) = &setup.data_directory {
            let files = AndroidTalkBackRestoreFiles::new(data_directory);
            connection.attach_talkback_restore(device_id.clone(), files).await;
        }
        match runner {
            Some(runner) => connection.activate_runner(runner).await,
            None => self.start_unlock_watcher(&connection, launch, setup, route),
        }
        Ok(connection)
    }

    /// Where the rotation the user had is journaled; it needs a transport id to read through.
    fn rotation_journal(
        setup: &AndroidDeviceRunnerSetup,
        device_id: &DeviceId,
        route: &AndroidPhysicalRoute,
    ) -> Option<AndroidRotationJournal> {
        let directory = setup.rotation_journal_directory.as_ref()?;
        let transport_id = route.transport_id.clone()?;
        let name: String = device_id.as_str().bytes().map(|byte| format!("{byte:02x}")).collect();
        Some(AndroidRotationJournal { file: directory.join(format!("{name}.json")), transport_id })
    }

    /// A failing restore must not keep the device from opening: the journal stays, and the end of
    /// this Session (or the next acquisition) tries again.
    async fn restore_rotation_left(
        &self,
        setup: &AndroidDeviceRunnerSetup,
        device_id: &DeviceId,
        journal: Option<&AndroidRotationJournal>,
    ) {
        let Some(journal) = journal else { return };
        let rotation = AndroidInterfaceRotation {
            journal: journal.file.clone(),
            adb_path: setup.adb_path.clone(),
            transport_id: journal.transport_id.clone(),
            executor: self.command_runner.clone(),
        };
        if let Err(error) = rotation.restore().await {
            RUNNER.debug(
                "android_rotation_restore_pending_at_open",
                &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(&error))],
            );
        }
    }

    /// Hands the generation its undo; `false` when it is already stale.
    fn attach_undo(&self, cleanup: &Arc<AndroidRunnerSessionCleanup>, token: &GenerationToken, serial: &str) -> bool {
        let teardown: AndroidRunnerTeardown = {
            let cleanup = cleanup.clone();
            Arc::new(move || {
                let cleanup = cleanup.clone();
                Box::pin(async move { cleanup.run().await })
            })
        };
        // The generation's own serial is captured here: cleanup unbinds the live route before the
        // quarantine recovery runs, so the adapter cannot compare against it later.
        let recovery: AndroidRunnerRecovery = {
            let (cleanup, serial) = (cleanup.clone(), serial.to_owned());
            Arc::new(move |reachable_serial| {
                let (cleanup, serial) = (cleanup.clone(), serial.clone());
                Box::pin(async move { cleanup.recover(reachable_serial.filter(|other| *other != serial)).await })
            })
        };
        // The route binding ends with the generation, however it ends.
        let (this, device_id) = (self.this.clone(), token.device_id.clone());
        self.state.attach_teardown(teardown, recovery, token)
            && cleanup.attach_host_resource(move || async move {
                if let Some(adapter) = this.upgrade() {
                    adapter.unbind_generation(&device_id);
                }
            })
    }

    /// The pinned scrcpy server, one store for the mirror and the sound of a recording.
    fn scrcpy_artifact_provider(&self, cache_directory: &Path) -> AndroidScrcpyArtifactProvider {
        let (store, cache_directory) = (self.scrcpy_artifact_store.clone(), cache_directory.to_path_buf());
        Arc::new(move || {
            let (store, cache_directory) = (store.clone(), cache_directory.clone());
            Box::pin(async move { store.materialize(&cache_directory, None).await })
        })
    }

    /// The mirror of one generation: the pinned scrcpy server over the generation's adb route,
    /// started by the first viewer or the first input before the Runner. Each session packet (a
    /// turn) reads the geometry again over adb, so the frame matches the turned screen.
    fn make_stream_hub(
        &self,
        adb_path: &Path,
        serial: &str,
        cache_directory: &Path,
        policy: &RuntimePolicy,
    ) -> TrailResult<Arc<AndroidScreenStreamHub>> {
        let deadline = Duration::from_nanos(policy.connection_deadline_nanoseconds);
        let reader = Arc::new(AndroidDisplayGeometryReader::new(
            adb_path,
            serial,
            self.command_runner.clone(),
            deadline.min(Duration::from_secs(10)),
        ));
        let sampler = Arc::new(AndroidScreenshotVisualSampler::new(Arc::new(VisualScreenshots(
            AndroidScreenshotCapturer::new(),
        ))));
        let source = AndroidScrcpyScreenStreamSource::new(AndroidScrcpyScreenStreamDependencies {
            adb_path: adb_path.to_path_buf(),
            serial: serial.to_owned(),
            session_id: random_session_id()?,
            maximum_size: AndroidScrcpyLaunchConfiguration::DEFAULT_MAXIMUM_SIZE,
            maximum_frames_per_second: AndroidScrcpyLaunchConfiguration::DEFAULT_MAXIMUM_FRAMES_PER_SECOND,
            video_bit_rate: AndroidScrcpyLaunchConfiguration::DEFAULT_VIDEO_BIT_RATE,
            startup_timeout: AndroidScrcpyScreenStreamDependencies::STARTUP_TIMEOUT,
            reset_video_timeout: AndroidScrcpyScreenStreamDependencies::RESET_VIDEO_TIMEOUT,
            artifact_provider: self.scrcpy_artifact_provider(cache_directory),
            tunnel_factory: adb_tunnel_factory(self.clock.clone()),
            process_factory: adb_process_factory(self.clock.clone()),
            geometry_resolver: AndroidScrcpyScreenStreamDependencies::encoded_geometry_resolver(),
            live_geometry: Some(Arc::new(move || {
                let reader = reader.clone();
                Box::pin(async move { reader.read().await.map_err(display_read_error) })
            })),
            visual_sampler: Some({
                let (adb_path, serial, clock) = (adb_path.to_path_buf(), serial.to_owned(), self.clock.clone());
                Arc::new(move |geometry| {
                    let (sampler, adb_path, serial) = (sampler.clone(), adb_path.clone(), serial.clone());
                    let captured_at = clock.now();
                    Box::pin(async move { sampler.sample(adb_path, serial, geometry, captured_at, deadline).await })
                })
            }),
            clock: self.clock.clone(),
        });
        Ok(AndroidScreenStreamHub::new(Arc::new(source), self.clock.clone()))
    }

    /// The shared launcher; the target check is this route: still listed and usable, same transport
    /// id (a replug is another transport) and same boot.
    fn runner_launcher(&self, setup: &AndroidDeviceRunnerSetup, route: &AndroidPhysicalRoute) -> AndroidRunnerLauncher {
        let (this, route) = (self.this.clone(), route.clone());
        AndroidRunnerLauncher::new(AndroidRunnerLauncherParts {
            artifact_materializer: self.artifact_materializer.clone(),
            artifact_inputs: setup.artifact_inputs.clone(),
            installer: self.installer.clone(),
            process_supervisor: self.process_supervisor.clone(),
            session_opener: self.session_opener.clone(),
            command_runner: self.command_runner.clone(),
            guest_port: setup.guest_port,
            confirm_target: Arc::new(move |context| {
                let (this, route) = (this.clone(), route.clone());
                Box::pin(async move {
                    this.upgrade()
                        .and_then(|adapter| adapter.usable_route(&context.device_id, &context.boot_identity))
                        .filter(|current| {
                            current.adb_serial == route.adb_serial && current.transport_id == route.transport_id
                        })
                        .map(|current| current.adb_serial)
                        .ok_or_else(|| {
                            TrailError::new(
                                TrailErrorCode::DeviceChanged,
                                "The Android device's adb connection changed during Session setup.",
                            )
                            .retryable(true)
                        })
                })
            }),
        })
    }

    /// The task that starts the Runner after the first unlock; the Session's cleanup owns it.
    fn start_unlock_watcher(
        &self,
        connection: &Arc<AndroidDeviceSessionConnection>,
        launch: AndroidRunnerLaunchContext,
        setup: &AndroidDeviceRunnerSetup,
        route: &AndroidPhysicalRoute,
    ) {
        DEVICE.debug(
            "android_device_session_locked",
            &[
                ("serial", LogValue::private(&launch.initial_serial)),
                ("generation", LogValue::public(launch.token.ordinal)),
            ],
        );
        let Some(this) = self.this.upgrade() else { return };
        let cleanup = launch.cleanup.clone();
        let launcher = self.runner_launcher(setup, route);
        let (connection, poll_interval) = (connection.clone(), setup.unlock_poll_interval);
        let watcher = OwnedTask::spawn(async move {
            this.watch_for_first_unlock(&connection, &launch, &launcher, poll_interval).await;
        });
        // A watcher the cleanup refuses is dropped with the call, which cancels it.
        if !cleanup.attach_unlock_watcher(watcher) {
            DEVICE.debug("android_device_unlock_watcher_rejected", &[]);
        }
    }

    /// Waits for the first unlock after a boot (user storage available), then starts the Runner
    /// once. Trail never unlocks the device. Cancelled by the Session's cleanup.
    async fn watch_for_first_unlock(
        &self,
        connection: &AndroidDeviceSessionConnection,
        launch: &AndroidRunnerLaunchContext,
        launcher: &AndroidRunnerLauncher,
        poll_interval: Duration,
    ) {
        let serial = &launch.initial_serial;
        let stopped = OnDrop::new(|| {
            DEVICE.debug("android_device_unlock_watch_stopped", &[("serial", LogValue::private(serial))]);
        });
        loop {
            self.clock.sleep_until(monotonic_deadline(poll_interval, self.clock.now())).await;
            let storage =
                AndroidRunnerLauncher::user_storage_state(&launch.adb_path, serial, &self.command_runner).await;
            if storage == AndroidRunnerUserStorageState::Available {
                break;
            }
        }
        connection.begin_unlocking();
        match launcher.launch(launch).await {
            Ok(runner) => connection.activate_runner(runner).await,
            Err(error) => {
                let mapped = AndroidRunnerLauncher::map_setup_error(&error);
                DEVICE.debug(
                    "android_device_unlock_runner_launch_failed",
                    &[("serial", LogValue::private(serial)), ("code", LogValue::private(mapped.code))],
                );
                connection.fail_runner(mapped);
            }
        }
        stopped.disarm();
    }

    async fn rollback(&self, progress: &SetupProgress, token: &GenerationToken) -> SessionTeardownReport {
        let report = match &progress.cleanup {
            Some(cleanup) => cleanup.run().await,
            None => {
                if progress.reserved {
                    self.state.release(token);
                }
                SessionTeardownReport::clean()
            }
        };
        // Only this generation's own binding: a refused second Session must not unbind the first.
        if progress.bound {
            self.unbind_generation(&token.device_id);
        }
        report
    }

    pub(super) async fn recover(&self, device_id: &DeviceId) -> SessionTeardownReport {
        if device_id.namespace() != DeviceNamespace::AndroidDevice {
            return SessionTeardownReport::clean();
        }
        let Some(recovery) = self.state.recovery_action(device_id) else { return SessionTeardownReport::clean() };
        // The generation's own adb serial can be gone (the cable was pulled) while the same boot is
        // still reachable over another route; the proof then rides that one. A different boot is
        // never bridged: that is a reboot, with its own semantics.
        let reachable_serial = self
            .state
            .token(device_id)
            .and_then(|token| self.usable_route(device_id, token.boot_identity.as_str()))
            .map(|route| route.adb_serial);
        let mut report = recovery(reachable_serial).await;
        if report.resource_absence_proven {
            self.state.clear(device_id);
            self.unbind_generation(device_id);
            return report;
        }
        // Out of reach is not a Runner failure: the quarantine keeps saying disconnected.
        let devices = self.presence.current().devices;
        if observation_of(&devices, device_id).and_then(|observation| observation.active_route()).is_none() {
            report.failures.push(CleanupFailure::new(
                Self::ADAPTER_ID,
                TrailErrorCode::DeviceNotReady,
                "The device is disconnected; the next Session retires what its last one left on it.",
            ));
        }
        report
    }
}

/// scrcpy's `scid`: 31 bits, never zero.
fn random_session_id() -> TrailResult<u32> {
    let mut bytes = [0u8; 4];
    getrandom::fill(&mut bytes)
        .map_err(|_| TrailError::new(TrailErrorCode::Internal, "The system has no random numbers for the mirror."))?;
    Ok((u32::from_le_bytes(bytes) & 0x7FFF_FFFF).max(1))
}
