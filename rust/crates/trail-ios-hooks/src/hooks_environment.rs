//! The launchd environment of a Simulator that carries the hooks, and the commands that change it.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::SimulatorCommand;
use trail_logging::LogValue;

use crate::LOG;
use crate::hooks_coordinator::IosSimulatorHooksCoordinator;

const DYLIB: &str = "DYLD_INSERT_LIBRARIES";
const BUNDLE_IDS: &str = "TRAIL_HOOKS_BUNDLE_IDS";
pub(crate) const PROXY_CONFIG: &str = "TRAIL_PROXY_CONFIG";
const CAMERA_CONFIG: &str = "TRAIL_CAMERA_CONFIG";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct RemoteState {
    pub dylib_path: Option<String>,
    pub bundle_ids: Option<String>,
    pub proxy_config_path: Option<String>,
    pub camera_config_path: Option<String>,
}

/// One variable with its value before and after.
type Change<'a> = (&'static str, &'a Option<String>, &'a Option<String>);

impl IosSimulatorHooksCoordinator {
    pub(crate) async fn remote_state(&self, native_identifier: &str) -> TrailResult<RemoteState> {
        Ok(RemoteState {
            dylib_path: self.getenv(DYLIB, native_identifier).await?,
            bundle_ids: self.getenv(BUNDLE_IDS, native_identifier).await?,
            proxy_config_path: self.getenv(PROXY_CONFIG, native_identifier).await?,
            camera_config_path: self.getenv(CAMERA_CONFIG, native_identifier).await?,
        })
    }

    pub(crate) async fn apply(
        &self,
        desired: &RemoteState,
        current: &RemoteState,
        native_identifier: &str,
    ) -> TrailResult<()> {
        self.change(
            [
                (BUNDLE_IDS, &current.bundle_ids, &desired.bundle_ids),
                (PROXY_CONFIG, &current.proxy_config_path, &desired.proxy_config_path),
                (CAMERA_CONFIG, &current.camera_config_path, &desired.camera_config_path),
                (DYLIB, &current.dylib_path, &desired.dylib_path),
            ],
            native_identifier,
        )
        .await
    }

    /// The network clear without an owner removes the dylib before its allowlist.
    pub(crate) async fn apply_ownerless_clear(
        &self,
        desired: &RemoteState,
        current: &RemoteState,
        native_identifier: &str,
    ) -> TrailResult<()> {
        self.change(
            [
                (CAMERA_CONFIG, &current.camera_config_path, &desired.camera_config_path),
                (DYLIB, &current.dylib_path, &desired.dylib_path),
                (BUNDLE_IDS, &current.bundle_ids, &desired.bundle_ids),
            ],
            native_identifier,
        )
        .await
    }

    async fn change<const N: usize>(&self, changes: [Change<'_>; N], native_identifier: &str) -> TrailResult<()> {
        for (name, old, new) in changes {
            if old != new {
                self.set_or_unset(name, new.as_deref(), native_identifier).await?;
            }
        }
        Ok(())
    }

    /// Writes every variable of `state`; `false` when one could not be.
    pub(crate) async fn restore_remote(&self, state: &RemoteState, native_identifier: &str) -> bool {
        let mut restored = true;
        for (name, value) in [
            (BUNDLE_IDS, &state.bundle_ids),
            (PROXY_CONFIG, &state.proxy_config_path),
            (CAMERA_CONFIG, &state.camera_config_path),
            (DYLIB, &state.dylib_path),
        ] {
            if let Err(error) = self.set_or_unset(name, value.as_deref(), native_identifier).await {
                restored = false;
                LOG.debug(
                    "Failed to restore iOS hook environment after mutation failure",
                    &[("variable", LogValue::private(name)), ("cause", LogValue::error(&error))],
                );
            }
        }
        restored
    }

    async fn getenv(&self, name: &str, native_identifier: &str) -> TrailResult<Option<String>> {
        let command = self.launchctl(&["getenv", name], native_identifier);
        let result = self.command_executor.run(command, self.timeout).await?;
        if !result.termination.succeeded() {
            return Ok(None);
        }
        let value = result.standard_output.trim();
        Ok((!value.is_empty()).then(|| value.to_owned()))
    }

    async fn set_or_unset(&self, name: &str, value: Option<&str>, native_identifier: &str) -> TrailResult<()> {
        match value {
            Some(value) => {
                let command = self.launchctl(&["setenv", name, value], native_identifier);
                self.require_success(command, native_identifier).await
            }
            None => self.unsetenv(name, native_identifier).await,
        }
    }

    pub(crate) async fn unsetenv(&self, name: &str, native_identifier: &str) -> TrailResult<()> {
        let command = self.launchctl(&["unsetenv", name], native_identifier);
        self.require_success(command, native_identifier).await
    }

    pub(crate) async fn add_root_certificate(&self, native_identifier: &str, path: &str) -> TrailResult<()> {
        let command = SimulatorCommand::new(
            self.configuration.xcrun_path.clone(),
            ["simctl", "keychain", native_identifier, "add-root-cert", path],
        )
        .output_limit_bytes(64 * 1_024);
        self.require_success(command, native_identifier).await
    }

    async fn require_success(&self, command: SimulatorCommand, native_identifier: &str) -> TrailResult<()> {
        let result = self.command_executor.run(command, self.timeout).await?;
        if result.termination.succeeded() {
            return Ok(());
        }
        LOG.debug(
            "iOS hook command failed",
            &[("device", LogValue::private(native_identifier)), ("termination", LogValue::private(result.termination))],
        );
        Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The iOS Simulator hook environment mutation failed.",
        )
        .retryable(true)
        .detail("device", native_identifier))
    }

    fn launchctl(&self, arguments: &[&str], native_identifier: &str) -> SimulatorCommand {
        let mut all = vec!["simctl", "spawn", native_identifier, "launchctl"];
        all.extend_from_slice(arguments);
        SimulatorCommand::new(self.configuration.xcrun_path.clone(), all).output_limit_bytes(64 * 1_024)
    }
}
