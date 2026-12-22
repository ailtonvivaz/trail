//! The network and camera mutations of the hooks.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_tools::CameraAppCaptureState;

use crate::LOG;
use crate::files::remove_if_present;
use crate::hooks_coordinator::IosSimulatorHooksCoordinator;
use crate::hooks_environment::{PROXY_CONFIG, RemoteState};
use crate::hooks_ownership::{DeviceHookState, HookDomain, HookOwner, domain_error, owner_detail};
use crate::hooks_paths::{HookOwnerIdentity, IosSimulatorHooksPaths};
use crate::hooks_records::{
    CameraCaptureStateFile, CameraConfig, CameraHandshake, LocalSnapshot, NetworkConfig, NetworkHandshake, write_record,
};
use crate::hooks_transaction::Rollback;

/// What a network activation points the app at.
#[derive(Debug, Clone, Copy)]
pub struct NetworkActivationRequest<'a> {
    pub host: &'a str,
    pub port: i64,
    pub traffic_id: &'a str,
    pub application_id: &'a str,
    pub ca_certificate_path: Option<&'a str>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkActivation {
    pub proxy: String,
    pub ca_installed: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NetworkProbe {
    pub verified: bool,
    pub traffic_id: Option<String>,
    pub process_id: Option<i64>,
    pub reason: Option<&'static str>,
}

impl NetworkProbe {
    fn unverified(reason: &'static str) -> Self {
        Self { reason: Some(reason), ..Self::default() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CameraHookActivation {
    pub config_path: String,
    pub handshake_path: String,
    pub requires_relaunch: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CameraHookProbe {
    pub verified: bool,
    pub process_id: Option<i64>,
    pub capture_state: Option<CameraAppCaptureState>,
    pub reason: Option<&'static str>,
}

impl CameraHookProbe {
    pub(crate) fn unverified(reason: &'static str) -> Self {
        Self { reason: Some(reason), ..Self::default() }
    }
}

fn files_failure(error: std::io::Error) -> TrailError {
    LOG.debug("The iOS hook files could not be changed", &[("cause", LogValue::error(&error))]);
    TrailError::new(TrailErrorCode::Internal, "The iOS hook files could not be changed.")
}

fn prepare_directory(paths: &IosSimulatorHooksPaths) -> TrailResult<()> {
    std::fs::create_dir_all(&paths.directory).map_err(files_failure)
}

fn text(path: &std::path::Path) -> String {
    path.to_string_lossy().into_owned()
}

impl IosSimulatorHooksCoordinator {
    pub async fn activate_network(
        &self,
        native_identifier: &str,
        owner: &HookOwnerIdentity,
        request: NetworkActivationRequest<'_>,
    ) -> TrailResult<NetworkActivation> {
        let transaction = self.transaction(native_identifier).await;

        let paths = self.paths(native_identifier);
        let previous = self.remote_state(native_identifier).await?;
        let snapshot = LocalSnapshot::take(&paths).map_err(files_failure)?;
        let dylib = self.require_dylib(HookDomain::Network).await?;
        let mut next = self.state(native_identifier).unwrap_or_else(|| DeviceHookState::new(previous.clone()));
        let claim = HookOwner {
            identity: owner.clone(),
            application_id: request.application_id.to_owned(),
            config_path: text(&paths.network_config),
        };
        next.claim(HookDomain::Network, claim, dylib, native_identifier)?;

        let rollback = Rollback::new(
            self,
            &transaction,
            native_identifier,
            snapshot,
            Some((previous.clone(), "network activation")),
        );
        let mutation = async {
            prepare_directory(&paths)?;
            remove_if_present(&paths.network_handshake).map_err(files_failure)?;
            let config = NetworkConfig {
                enabled: true,
                host: Some(request.host.to_owned()),
                port: Some(request.port),
                traffic_id: Some(request.traffic_id.to_owned()),
                application_id: Some(request.application_id.to_owned()),
                handshake_path: Some(text(&paths.network_handshake)),
                session_id: Some(owner.session_id.clone()),
                generation: Some(owner.generation),
            };
            write_record(&config, &paths.network_config).map_err(files_failure)?;
            if let Some(certificate) = request.ca_certificate_path {
                self.add_root_certificate(native_identifier, certificate).await?;
            }
            self.apply(&next.desired(), &previous, native_identifier).await
        }
        .await;
        if let Err(error) = mutation {
            rollback.roll_back().await;
            return Err(error);
        }
        self.remember(native_identifier, next);
        rollback.commit();

        Ok(NetworkActivation {
            proxy: format!("{}:{}", request.host, request.port),
            ca_installed: request.ca_certificate_path.is_some(),
        })
    }

    /// Clears the network hooks whoever owns them, so a proxy a previous daemon left can be removed.
    pub async fn deactivate_network_of_any_owner(&self, native_identifier: &str) -> TrailResult<()> {
        let transaction = self.transaction(native_identifier).await;

        let paths = self.paths(native_identifier);
        let snapshot = LocalSnapshot::take(&paths).map_err(files_failure)?;
        prepare_directory(&paths)?;
        write_record(&NetworkConfig::default(), &paths.network_config).map_err(files_failure)?;
        remove_if_present(&paths.network_handshake).map_err(files_failure)?;

        let rollback = Rollback::new(self, &transaction, native_identifier, snapshot, None);
        let mutation = async {
            self.unsetenv(PROXY_CONFIG, native_identifier).await?;
            let observed = self.remote_state(native_identifier).await?;
            let current = RemoteState { proxy_config_path: None, ..observed.clone() };
            let mut next = self
                .state(native_identifier)
                .unwrap_or_else(|| DeviceHookState::recovered(&observed, HookDomain::Network));
            next.network = None;
            self.apply_ownerless_clear(&next.desired(), &current, native_identifier).await?;
            Ok::<_, TrailError>(next)
        }
        .await;
        match mutation {
            Ok(next) => {
                self.remember(native_identifier, next);
                rollback.commit();
                Ok(())
            }
            Err(error) => {
                rollback.roll_back().await;
                Err(error)
            }
        }
    }

    pub async fn deactivate_network(&self, native_identifier: &str, owner: &HookOwnerIdentity) -> TrailResult<()> {
        self.deactivate(HookDomain::Network, native_identifier, owner).await
    }

    /// Whether the app loaded the network hook. Without an owner, whatever owner configured it.
    pub async fn probe_network(
        &self,
        native_identifier: &str,
        owner: Option<&HookOwnerIdentity>,
        traffic_id: &str,
        application_id: &str,
    ) -> TrailResult<NetworkProbe> {
        let _transaction = self.transaction(native_identifier).await;
        if let Some(owner) = owner {
            self.require_owner(owner, HookDomain::Network, native_identifier)?;
        }

        let paths = self.paths(native_identifier);
        let handshake = read_handshake::<NetworkHandshake>(&paths.network_handshake);
        let handshake = match handshake {
            Ok(handshake) => handshake,
            Err(error) => {
                LOG.debug(
                    "Network hook probe could not read or validate its handshake",
                    &[("device", LogValue::private(native_identifier)), ("cause", LogValue::private(error))],
                );
                return Ok(NetworkProbe::unverified("network-handshake-unavailable"));
            }
        };
        if handshake.bundle_id != application_id || handshake.traffic_id != traffic_id || handshake.process_id <= 0 {
            return Ok(NetworkProbe::unverified("network-handshake-mismatch"));
        }
        if !(self.process_is_alive)(handshake.process_id, native_identifier) {
            return Ok(NetworkProbe::unverified("network-process-not-running"));
        }
        Ok(NetworkProbe {
            verified: true,
            traffic_id: Some(traffic_id.to_owned()),
            process_id: Some(handshake.process_id),
            reason: None,
        })
    }

    pub async fn activate_camera(
        &self,
        native_identifier: &str,
        owner: &HookOwnerIdentity,
        application_id: &str,
        frame_path: &str,
    ) -> TrailResult<CameraHookActivation> {
        let transaction = self.transaction(native_identifier).await;

        let paths = self.paths(native_identifier);
        let previous = self.remote_state(native_identifier).await?;
        let snapshot = LocalSnapshot::take(&paths).map_err(files_failure)?;
        let dylib = self.require_dylib(HookDomain::Camera).await?;
        let mut next = self.state(native_identifier).unwrap_or_else(|| DeviceHookState::new(previous.clone()));
        let claim = HookOwner {
            identity: owner.clone(),
            application_id: application_id.to_owned(),
            config_path: text(&paths.camera_config),
        };
        next.claim(HookDomain::Camera, claim, dylib, native_identifier)?;

        let rollback = Rollback::new(
            self,
            &transaction,
            native_identifier,
            snapshot,
            Some((previous.clone(), "camera activation")),
        );
        let mutation = async {
            prepare_directory(&paths)?;
            self.carry_over_camera_handshake(&paths, owner, application_id, native_identifier)?;
            let config = CameraConfig {
                enabled: true,
                frame_path: Some(frame_path.to_owned()),
                handshake_path: Some(text(&paths.camera_handshake)),
                capture_state_path: Some(text(&paths.camera_capture_state)),
                application_id: Some(application_id.to_owned()),
                session_id: Some(owner.session_id.clone()),
                generation: Some(owner.generation),
            };
            write_record(&config, &paths.camera_config).map_err(files_failure)?;
            self.apply(&next.desired(), &previous, native_identifier).await
        }
        .await;
        if let Err(error) = mutation {
            rollback.roll_back().await;
            return Err(error);
        }
        self.remember(native_identifier, next);
        rollback.commit();

        Ok(CameraHookActivation {
            config_path: text(&paths.camera_config),
            handshake_path: text(&paths.camera_handshake),
            requires_relaunch: true,
        })
    }

    /// A hook already loaded in a live process of the same app keeps proving itself: it writes its
    /// handshake once per process and reads `camera.json` again on its own, so deleting the
    /// handshake on every configuration (a new Session, a restarted daemon) would report a working
    /// hook as missing until the app is relaunched. The surviving handshake is issued again for the
    /// new owner only when its pid is still a live process of this Simulator and the app is the
    /// same; any other handshake is removed.
    fn carry_over_camera_handshake(
        &self,
        paths: &IosSimulatorHooksPaths,
        owner: &HookOwnerIdentity,
        application_id: &str,
        native_identifier: &str,
    ) -> TrailResult<()> {
        let mut existing = None;
        if paths.camera_handshake.exists() {
            match read_handshake::<CameraHandshake>(&paths.camera_handshake) {
                Ok(handshake) => existing = Some(handshake),
                Err(error) => LOG.debug(
                    "Camera handshake could not be read before reconfiguration; removing it",
                    &[("device", LogValue::private(native_identifier)), ("cause", LogValue::private(error))],
                ),
            }
        }
        let surviving = existing.filter(|existing| {
            existing.bundle_id == application_id
                && existing.process_id > 0
                && (self.process_is_alive)(existing.process_id, native_identifier)
        });
        let Some(existing) = surviving else {
            remove_if_present(&paths.camera_handshake).map_err(files_failure)?;
            return remove_if_present(&paths.camera_capture_state).map_err(files_failure);
        };
        let reissued =
            CameraHandshake { session_id: owner.session_id.clone(), generation: owner.generation, ..existing };
        write_record(&reissued, &paths.camera_handshake).map_err(files_failure)?;
        if let Some(capture) = read_capture_state(&paths.camera_capture_state, native_identifier)
            && (capture.bundle_id != application_id || capture.process_id != reissued.process_id)
        {
            remove_if_present(&paths.camera_capture_state).map_err(files_failure)?;
        }
        Ok(())
    }

    pub fn camera_hooks_directory(&self, native_identifier: &str) -> std::path::PathBuf {
        self.paths(native_identifier).directory
    }

    pub async fn deactivate_camera(&self, native_identifier: &str, owner: &HookOwnerIdentity) -> TrailResult<()> {
        self.deactivate(HookDomain::Camera, native_identifier, owner).await
    }

    pub async fn probe_camera(
        &self,
        native_identifier: &str,
        owner: &HookOwnerIdentity,
        application_id: &str,
        expected_process_id: Option<i64>,
    ) -> TrailResult<CameraHookProbe> {
        let _transaction = self.transaction(native_identifier).await;
        self.require_owner(owner, HookDomain::Camera, native_identifier)?;

        let paths = self.paths(native_identifier);
        let handshake = match read_handshake::<CameraHandshake>(&paths.camera_handshake) {
            Ok(handshake) => handshake,
            Err(error) => {
                LOG.debug(
                    "Camera hook probe could not read or validate its handshake",
                    &[("device", LogValue::private(native_identifier)), ("cause", LogValue::private(error))],
                );
                return Ok(CameraHookProbe::unverified("camera-handshake-unavailable"));
            }
        };
        if handshake.bundle_id != application_id
            || handshake.process_id <= 0
            || handshake.session_id != owner.session_id
            || handshake.generation != owner.generation
            || expected_process_id.is_some_and(|expected| expected != handshake.process_id)
        {
            return Ok(CameraHookProbe::unverified("camera-handshake-mismatch"));
        }
        if !(self.process_is_alive)(handshake.process_id, native_identifier) {
            return Ok(CameraHookProbe::unverified("camera-process-not-running"));
        }
        let capture = read_capture_state(&paths.camera_capture_state, native_identifier)
            .filter(|file| file.bundle_id == application_id && file.process_id == handshake.process_id);
        let capture_state = match capture {
            Some(file) if file.active_sessions > 0 => CameraAppCaptureState::Streaming,
            Some(file) if file.has_captured => CameraAppCaptureState::Closed,
            _ => CameraAppCaptureState::Waiting,
        };
        Ok(CameraHookProbe {
            verified: true,
            process_id: Some(handshake.process_id),
            capture_state: Some(capture_state),
            reason: None,
        })
    }

    async fn deactivate(
        &self,
        domain: HookDomain,
        native_identifier: &str,
        owner: &HookOwnerIdentity,
    ) -> TrailResult<()> {
        let transaction = self.transaction(native_identifier).await;

        let Some(mut next) = self.state(native_identifier) else {
            return Err(domain_error(
                "The iOS hook domain has no owner in this coordinator generation.",
                domain,
                native_identifier,
            ));
        };
        let Some(existing) = next.owner(domain).take() else {
            if next.released(domain).as_ref() == Some(owner) {
                return Ok(());
            }
            return Err(domain_error(
                "The iOS hook domain is not owned by this Session generation.",
                domain,
                native_identifier,
            ));
        };
        if existing.identity != *owner {
            return Err(owner_detail(
                TrailError::new(
                    TrailErrorCode::SessionStale,
                    "The iOS hook operation belongs to a stale Session generation.",
                ),
                &existing,
                domain,
                native_identifier,
            ));
        }
        *next.released(domain) = Some(owner.clone());
        if !next.has_owner() {
            next.canonical_dylib_path = None;
        }

        let paths = self.paths(native_identifier);
        let previous = self.remote_state(native_identifier).await?;
        let snapshot = LocalSnapshot::take(&paths).map_err(files_failure)?;

        let operation = match domain {
            HookDomain::Network => "network deactivation",
            HookDomain::Camera => "camera deactivation",
        };
        let rollback =
            Rollback::new(self, &transaction, native_identifier, snapshot, Some((previous.clone(), operation)));
        let mutation = async {
            prepare_directory(&paths)?;
            match domain {
                HookDomain::Network => {
                    write_record(&NetworkConfig::default(), &paths.network_config).map_err(files_failure)?;
                    remove_if_present(&paths.network_handshake).map_err(files_failure)?;
                }
                HookDomain::Camera => {
                    write_record(&CameraConfig::default(), &paths.camera_config).map_err(files_failure)?;
                    remove_if_present(&paths.camera_handshake).map_err(files_failure)?;
                    remove_if_present(&paths.camera_capture_state).map_err(files_failure)?;
                }
            }
            self.apply(&next.desired(), &previous, native_identifier).await
        }
        .await;
        if let Err(error) = mutation {
            rollback.roll_back().await;
            return Err(error);
        }
        self.remember(native_identifier, next);
        rollback.commit();
        Ok(())
    }
}

fn read_handshake<T: serde::de::DeserializeOwned>(path: &std::path::Path) -> Result<T, String> {
    let data = std::fs::read(path).map_err(|error| error.to_string())?;
    serde_json::from_slice(&data).map_err(|error| error.to_string())
}

fn read_capture_state(path: &std::path::Path, native_identifier: &str) -> Option<CameraCaptureStateFile> {
    if !path.exists() {
        return None;
    }
    read_handshake(path)
        .map_err(|error| {
            LOG.debug(
                "Camera capture state file could not be read",
                &[("device", LogValue::private(native_identifier)), ("cause", LogValue::private(error))],
            );
        })
        .ok()
}
