//! An application's notification authorization in a booted Simulator, read and changed live.
//!
//! It talks to SpringBoard's BulletinBoard server from inside the Simulator, the way Settings does.
//! SpringBoard reads `Library/BulletinBoard/VersionedSectionInfo.plist` only at boot and keeps the
//! state in memory: a file written while the device runs changes nothing until the next boot, and
//! SpringBoard can no longer persist a choice made on screen if the file is kept from it. Measured
//! on iOS 26.2: through the settings connection a change is live in 0.5 s, the app under test keeps
//! running, Settings shows it, and it survives a reboot.
//!
//! The server never takes a decision back: a section set to "not determined" comes back denied,
//! and there is no call that removes a section. So `not_determined` removes the application's
//! section from the file and restarts SpringBoard, which reloads it (the apps running end with it).

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use serde_json::Value;
use tokio::time::Instant;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_guest::{IosSimulatorGuestHelper, IosSimulatorGuestHelperRecipe, IosSimulatorGuestHelperResult};
use trail_ios_toolchain::{IosSimulatorConfiguration, SharedCommandExecutor, SimulatorCommand, SimulatorCommandResult};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::PermissionStatus;

static LOG: Logger = Logger::new(Area::Ios, "notification-settings");

/// SpringBoard back and answering after a restart, measured at 3–6 s.
const SPRING_BOARD_RETURN_TIMEOUT: Duration = Duration::from_secs(30);
const DELETE_TIMEOUT: Duration = Duration::from_secs(10);
const STEP_TIMEOUT: Duration = Duration::from_secs(30);

/// The device's data directory (`…/CoreSimulator/Devices/<udid>/data`).
pub fn simulator_data_directory(udid: &str) -> PathBuf {
    std::env::home_dir().unwrap_or_default().join("Library/Developer/CoreSimulator/Devices").join(udid).join("data")
}

pub type SimulatorDataDirectory = Arc<dyn Fn(&str) -> PathBuf + Send + Sync>;

/// An application's notification authorization in a booted Simulator.
#[async_trait]
pub trait IosSimulatorNotificationSettingsControlling: Send + Sync {
    async fn notification_status(&self, bundle_id: &str, device_udid: &str) -> TrailResult<PermissionStatus>;

    /// Applies `status` (`not_determined`, `denied` or `granted`) and answers the state read back.
    /// `granted` and `denied` are live; taking a decision back (`not_determined`) restarts
    /// SpringBoard, which ends the apps that are running.
    async fn set_notification_status(
        &self,
        status: PermissionStatus,
        bundle_id: &str,
        display_name: &str,
        device_udid: &str,
    ) -> TrailResult<PermissionStatus>;
}

pub struct IosSimulatorNotificationSettingsController {
    helper: IosSimulatorGuestHelper,
    xcrun_path: String,
    command_executor: SharedCommandExecutor,
    data_directory: SimulatorDataDirectory,
    /// Pause between reads while SpringBoard restarts.
    spring_board_poll_interval: Duration,
}

impl IosSimulatorNotificationSettingsController {
    pub const RECIPE: IosSimulatorGuestHelperRecipe = IosSimulatorGuestHelperRecipe {
        name: "trail-sim-notification-settings",
        source: Some(include_str!(
            "../../../../../Sources/Platforms/iOS/TrailIOSSimulatorTools/Resources/trail-sim-notification-settings.m"
        )),
        version: "v1",
        frameworks: &["Foundation"],
        entitlements: &["com.apple.bulletinboard.settings"],
        deployment_target: IosSimulatorGuestHelperRecipe::DEFAULT_DEPLOYMENT_TARGET,
    };

    pub fn new(configuration: &IosSimulatorConfiguration, command_executor: SharedCommandExecutor) -> Self {
        Self::with_dependencies(
            configuration,
            command_executor,
            Arc::new(simulator_data_directory),
            Duration::from_millis(500),
        )
    }

    pub fn with_dependencies(
        configuration: &IosSimulatorConfiguration,
        command_executor: SharedCommandExecutor,
        data_directory: SimulatorDataDirectory,
        spring_board_poll_interval: Duration,
    ) -> Self {
        Self {
            helper: IosSimulatorGuestHelper::new(Self::RECIPE, configuration.clone(), command_executor.clone()),
            xcrun_path: configuration.xcrun_path.clone(),
            command_executor,
            data_directory,
            spring_board_poll_interval,
        }
    }

    async fn run_helper(&self, device_udid: &str, arguments: &[&str]) -> TrailResult<IosSimulatorGuestHelperResult> {
        let arguments: Vec<String> = arguments.iter().map(|argument| (*argument).to_owned()).collect();
        self.helper.run(device_udid, &arguments).await
    }

    async fn forget_decision(&self, bundle_id: &str, device_udid: &str) -> TrailResult<PermissionStatus> {
        if self.notification_status(bundle_id, device_udid).await? == PermissionStatus::NotDetermined {
            return Ok(PermissionStatus::NotDetermined);
        }
        let file = (self.data_directory)(device_udid)
            .join("Library/BulletinBoard/VersionedSectionInfo.plist")
            .to_string_lossy()
            .into_owned();
        // An immutable file would keep SpringBoard from saving anything.
        self.required(
            SimulatorCommand::new("/usr/bin/chflags", ["nouchg", &file]).output_limit_bytes(64 * 1_024),
            "unlock the notification settings",
        )
        .await?;
        let remove = format!("Delete :sectionInfo:{bundle_id}");
        let delete = self
            .command_executor
            .run(
                SimulatorCommand::new("/usr/libexec/PlistBuddy", ["-c", &remove, &file]).output_limit_bytes(64 * 1_024),
                DELETE_TIMEOUT,
            )
            .await?;
        if !delete.termination.succeeded() {
            // SpringBoard had not saved the section yet: the reload below forgets it all the same.
            if !format!("{}{}", delete.standard_output, delete.standard_error).contains("Does Not Exist") {
                return Err(command_failed("remove the notification decision", &delete));
            }
            LOG.debug(
                "No saved notification section; restarting SpringBoard to drop the live one",
                &[("bundleId", LogValue::hash(bundle_id))],
            );
        }
        self.required(
            SimulatorCommand::new(
                self.xcrun_path.clone(),
                ["simctl", "spawn", device_udid, "launchctl", "kickstart", "-k", "system/com.apple.SpringBoard"],
            )
            .output_limit_bytes(64 * 1_024),
            "restart SpringBoard",
        )
        .await?;
        self.status_after_spring_board_returns(bundle_id, device_udid).await
    }

    /// Reads until SpringBoard answers again; while it restarts the helper gets no answer (exit 4).
    async fn status_after_spring_board_returns(
        &self,
        bundle_id: &str,
        device_udid: &str,
    ) -> TrailResult<PermissionStatus> {
        let deadline = Instant::now() + SPRING_BOARD_RETURN_TIMEOUT;
        loop {
            let result = self.run_helper(device_udid, &["status", bundle_id]).await?;
            if result.succeeded() || Instant::now() >= deadline {
                return notification_status_from(&result);
            }
            LOG.debug(
                "SpringBoard not answering yet after restart",
                &[("device", LogValue::id(device_udid)), ("exit", LogValue::private(exit_text(&result)))],
            );
            tokio::time::sleep(self.spring_board_poll_interval).await;
        }
    }

    async fn required(&self, command: SimulatorCommand, operation: &str) -> TrailResult<()> {
        let result = self.command_executor.run(command, STEP_TIMEOUT).await?;
        if result.termination.succeeded() { Ok(()) } else { Err(command_failed(operation, &result)) }
    }
}

#[async_trait]
impl IosSimulatorNotificationSettingsControlling for IosSimulatorNotificationSettingsController {
    async fn notification_status(&self, bundle_id: &str, device_udid: &str) -> TrailResult<PermissionStatus> {
        notification_status_from(&self.run_helper(device_udid, &["status", bundle_id]).await?)
    }

    async fn set_notification_status(
        &self,
        status: PermissionStatus,
        bundle_id: &str,
        display_name: &str,
        device_udid: &str,
    ) -> TrailResult<PermissionStatus> {
        let value = match status {
            PermissionStatus::NotDetermined => return self.forget_decision(bundle_id, device_udid).await,
            PermissionStatus::Denied => "1",
            PermissionStatus::Granted => "2",
            _ => {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Notifications can be set to not_determined, denied or granted.",
                )
                .detail("status", status.as_str()));
            }
        };
        notification_status_from(&self.run_helper(device_udid, &["set", bundle_id, value, display_name]).await?)
    }
}

fn command_failed(operation: &str, result: &SimulatorCommandResult) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, format!("Could not {operation} in the iOS Simulator."))
        .retryable(true)
        .detail("cause", &result.standard_error)
}

fn exit_text(result: &IosSimulatorGuestHelperResult) -> String {
    result.exit_code.map_or_else(|| "signal".to_owned(), |code| code.to_string())
}

/// The helper's JSON line: `{"present":false}` (nothing recorded: the app has not asked) or
/// `{"present":true,"authorizationStatus":N}` with UNAuthorizationStatus values.
pub(crate) fn notification_status_from(result: &IosSimulatorGuestHelperResult) -> TrailResult<PermissionStatus> {
    if !result.succeeded() {
        return Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The iOS notification settings helper failed.",
        )
        .retryable(result.exit_code == Some(4))
        .detail("exitCode", exit_text(result))
        .detail("settingHelper", &result.standard_error));
    }
    let invalid = || {
        TrailError::new(TrailErrorCode::ProtocolMismatch, "The iOS notification settings helper returned invalid JSON.")
            .detail("output", &result.standard_output)
    };
    let object: serde_json::Map<String, Value> = serde_json::from_str(&result.standard_output).map_err(|error| {
        LOG.debug("The notification helper's answer did not parse", &[("cause", LogValue::error(&error))]);
        invalid()
    })?;
    let present = object.get("present").and_then(Value::as_bool).ok_or_else(invalid)?;
    if !present {
        return Ok(PermissionStatus::NotDetermined);
    }
    Ok(match object.get("authorizationStatus").and_then(Value::as_i64) {
        Some(0) => PermissionStatus::NotDetermined,
        Some(1) => PermissionStatus::Denied,
        // Authorized, provisional and ephemeral all deliver notifications.
        Some(2..=4) => PermissionStatus::Granted,
        _ => PermissionStatus::Unknown,
    })
}
