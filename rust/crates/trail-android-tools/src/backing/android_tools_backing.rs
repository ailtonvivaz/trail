//! The substrate of the Android tool providers (emulator and physical device).
//!
//! Every adb and Runner tool is implemented once, on [`AndroidToolsBacking`]. A platform only says
//! how it reaches the device ([`AndroidToolsPlatform`]) and which tools are its own.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use serde::Serialize;
use trail_android::adb_device_tracker::AndroidAdbDeviceTracker;
use trail_android::command::{AndroidCommand, CommandErrorKind, CommandResult, CommandRunner, SharedCommandRunner};
use trail_android::{
    AndroidDeviceListChanges, AndroidLogFollowing, AndroidRunningInstance, AndroidScreenReaderConnection,
    AndroidSubprocessLogFollower,
};
use trail_android_runner::{
    AndroidRunnerAccessibilityToolsConnection, AndroidRunnerClipboardToolsConnection,
    AndroidRunnerRegionalToolsConnection,
};
use trail_base::{
    Capabilities, CapabilityRequest, ContinuousRuntimeClock, DeviceId, DeviceNamespace, SharedClock, TrailError,
    TrailErrorCode, TrailResult,
};
use trail_device::{DeviceRestoreKey, DeviceRestoreLifetime, DiagnosticField, SafeDiagnostic};
use trail_diagnostics::{
    AppDataChangeObserving, AppDataToolProvider, LogsToolProvider, PerformanceSamplingCoordinator,
    PerformanceToolProvider,
};
use trail_logging::{Area, LogValue, Logger};
use trail_react_native::ReactNativeToolProvider;
use trail_runtime::{ConfirmableEffect, ConfirmationRequest, SessionCallConfirmation};
use trail_tools::{
    AccessibilityToolProvider, ClipboardToolProvider, PermissionsChangeObserving, PermissionsToolProvider,
    RegionalToolProvider, ScreenReaderSpeechChangeObserving, ScreenReaderToolProvider, ToolCapabilityAvailability,
    ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolProvider, ToolSessionContext,
};

use crate::accessibility::AndroidAccessibilitySettingsRestoreStore;
use crate::screen_reader::AndroidScreenReaderRestoreStore;

static LOG: Logger = Logger::new(Area::Android, "environment");

/// Command and stream timeouts of the Android tool providers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidToolsPolicy {
    pub command_timeout: Duration,
    pub stream_termination_timeout: Duration,
}

impl Default for AndroidToolsPolicy {
    fn default() -> Self {
        Self { command_timeout: Duration::from_secs(15), stream_termination_timeout: Duration::from_secs(5) }
    }
}

/// What the Session's Runner can serve right now, probed once per capability catalog.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub struct AndroidRunnerToolsReadiness {
    pub accessibility: bool,
    pub clipboard: bool,
    pub clipboard_write: bool,
    pub talkback_installed: bool,
    pub regional: bool,
}

/// How one Android platform reaches its device, and the tools only it has.
#[async_trait]
pub trait AndroidToolsPlatform: Send + Sync + Sized + 'static {
    fn provider_id(&self) -> &'static str;

    fn namespace(&self) -> DeviceNamespace;

    /// `true` on a physical phone: a change to the clipboard or the accessibility settings needs
    /// the person's confirmation and is written to the restore ledger BEFORE it happens, so the
    /// Runtime puts the device back. The Emulator is disposable.
    fn guards_device_changes(&self) -> bool {
        false
    }

    /// Fails for a context of a device this platform does not serve.
    fn validate(&self, context: &ToolSessionContext) -> TrailResult<()>;

    async fn require_instance(&self, context: &ToolSessionContext) -> TrailResult<AndroidRunningInstance>;

    async fn confirm_instance(
        &self,
        expected: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<()>;

    /// `true` where crashes are watched only through the Session the device already has: a phone is
    /// the person's own, and the watch never opens one. What died in between enters through the
    /// history.
    fn watches_crashes_through_session(&self) -> bool {
        false
    }

    /// The running instance of a device for a crash watch, which holds no lease.
    async fn crash_watch_instance(&self, device_id: &DeviceId) -> TrailResult<AndroidRunningInstance>;

    /// The platform's capability catalog.
    async fn capabilities(
        &self,
        tools: &AndroidToolsBacking<Self>,
        context: &ToolSessionContext,
    ) -> TrailResult<Vec<ToolCapabilityAvailability>>;

    /// Offers the tools only this platform has. The shared ones are offered by the backing.
    fn offer(tools: &Arc<AndroidToolsBacking<Self>>, request: &mut CapabilityRequest);
}

/// The tools of one Android platform: its provider.
pub struct AndroidToolsBacking<P> {
    pub platform: Arc<P>,
    pub adb_executable_path: Option<PathBuf>,
    pub host_tool_diagnostic: Option<SafeDiagnostic>,
    pub command_runner: SharedCommandRunner,
    pub policy: AndroidToolsPolicy,
    pub performance_sampling: Arc<PerformanceSamplingCoordinator>,
    /// What each Session found before it changed an accessibility setting.
    pub accessibility_restore_store: Arc<AndroidAccessibilitySettingsRestoreStore>,
    /// The TalkBack settings Trail changed, given back when it turns TalkBack off.
    pub screen_reader_restore_store: Arc<AndroidScreenReaderRestoreStore>,
    /// The adb server's device-list change signal (one fresh stream per call): what wakes the log
    /// follow's boot fence. Where it gives no signal (tests, adb server away) the fence's safety
    /// interval is what notices a changed instance.
    pub device_changes: AndroidDeviceListChanges,
    pub log_follower: Arc<dyn AndroidLogFollowing>,
    pub clock: SharedClock,
}

impl<P> Clone for AndroidToolsBacking<P> {
    fn clone(&self) -> Self {
        Self {
            platform: self.platform.clone(),
            adb_executable_path: self.adb_executable_path.clone(),
            host_tool_diagnostic: self.host_tool_diagnostic.clone(),
            command_runner: self.command_runner.clone(),
            policy: self.policy,
            performance_sampling: self.performance_sampling.clone(),
            accessibility_restore_store: self.accessibility_restore_store.clone(),
            screen_reader_restore_store: self.screen_reader_restore_store.clone(),
            device_changes: self.device_changes.clone(),
            log_follower: self.log_follower.clone(),
            clock: self.clock.clone(),
        }
    }
}

/// adb's own device tracking (`host:track-devices-l`), as the daemon's device catalog uses.
pub(crate) fn adb_device_changes() -> AndroidDeviceListChanges {
    Arc::new(|| {
        let environment = std::env::vars().collect();
        AndroidAdbDeviceTracker::new(
            &environment,
            Arc::new(|message: &str| {
                static TRACKER: Logger = Logger::new(Area::Android, "observability");
                TRACKER.debug("android_device_tracking", &[("detail", LogValue::private(message))]);
            }),
        )
        .changes()
    })
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    pub fn new(
        platform: P,
        adb_executable_path: Option<PathBuf>,
        host_tool_diagnostic: Option<SafeDiagnostic>,
        command_runner: SharedCommandRunner,
    ) -> Self {
        Self {
            platform: Arc::new(platform),
            adb_executable_path,
            host_tool_diagnostic,
            command_runner,
            policy: AndroidToolsPolicy::default(),
            performance_sampling: Arc::default(),
            accessibility_restore_store: Arc::default(),
            screen_reader_restore_store: Arc::default(),
            device_changes: adb_device_changes(),
            log_follower: Arc::new(AndroidSubprocessLogFollower),
            clock: Arc::new(ContinuousRuntimeClock),
        }
    }

    pub(crate) fn id(&self) -> &'static str {
        self.platform.provider_id()
    }

    pub(crate) fn validate(&self, context: &ToolSessionContext) -> TrailResult<()> {
        self.platform.validate(context)
    }

    pub(crate) async fn require_instance(&self, context: &ToolSessionContext) -> TrailResult<AndroidRunningInstance> {
        self.platform.require_instance(context).await
    }

    pub(crate) async fn confirm_instance(
        &self,
        expected: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        self.platform.confirm_instance(expected, context).await
    }

    /// `confirmation_required` unless confirmed now or earlier in this Session. A no-op when this
    /// platform does not guard device changes.
    pub(crate) fn confirm_device_change(
        &self,
        effect: ConfirmableEffect,
        summary: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        if !self.platform.guards_device_changes() {
            return Ok(());
        }
        context
            .access
            .require_confirmation(&ConfirmationRequest::new(effect, summary), SessionCallConfirmation::is_confirmed())
    }

    /// Writes what the device has now to the ledger, BEFORE the change; the first original of a key
    /// is kept. A no-op when this platform does not guard device changes.
    pub(crate) fn record_device_restore<V: Serialize>(
        &self,
        key: DeviceRestoreKey,
        original: &V,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        if !self.platform.guards_device_changes() {
            return Ok(());
        }
        context.access.record_restore(key, original, DeviceRestoreLifetime::Session)
    }

    pub async fn runner_tools_readiness(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<AndroidRunnerToolsReadiness> {
        let accessibility = available(
            context
                .access
                .with_platform_connection(|connection: Arc<dyn AndroidRunnerAccessibilityToolsConnection>| async move {
                    connection.supports_accessibility_tools().await
                })
                .await,
        )?;
        let clipboard = available(
            context
                .access
                .with_platform_connection(|connection: Arc<dyn AndroidRunnerClipboardToolsConnection>| async move {
                    connection.supports_clipboard_tools().await
                })
                .await,
        )?;
        let clipboard_write = clipboard
            && available(
                context
                    .access
                    .with_platform_connection(|connection: Arc<dyn AndroidRunnerClipboardToolsConnection>| async move {
                        connection.supports_clipboard_write().await
                    })
                    .await,
            )?;
        let talkback_installed = available(
            context
                .access
                .with_platform_connection(|connection: Arc<dyn AndroidScreenReaderConnection>| async move {
                    Ok(connection.talkback_observation_now().await?.installed())
                })
                .await,
        )?;
        let regional = available(
            context
                .access
                .with_platform_connection(|connection: Arc<dyn AndroidRunnerRegionalToolsConnection>| async move {
                    connection.supports_regional_tools().await
                })
                .await,
        )?;
        Ok(AndroidRunnerToolsReadiness { accessibility, clipboard, clipboard_write, talkback_installed, regional })
    }

    pub fn permissions_capability(&self) -> ToolCapabilityAvailability {
        let host_unavailable = self.adb_executable_path.is_none();
        let host_diagnostic = host_unavailable.then(|| self.environment_host_unavailable_diagnostic());
        let reset_diagnostic = SafeDiagnostic::new(
            "android_permissions_reset_best_effort",
            "Hard-restricted or non-revocable Android runtime permissions may remain unchanged after reset.",
            vec![
                DiagnosticField::new("providerId", self.id()),
                DiagnosticField::new("capability", ToolCapabilityId::Permissions.as_str()),
                DiagnosticField::new("operation", "reset"),
            ],
        );
        let ready = if host_unavailable { ToolCapabilityStatus::Unavailable } else { ToolCapabilityStatus::Ready };
        let degraded =
            if host_unavailable { ToolCapabilityStatus::Unavailable } else { ToolCapabilityStatus::Degraded };
        let reset = host_diagnostic.clone().unwrap_or(reset_diagnostic);
        ToolCapabilityAvailability::new(
            ToolCapabilityId::Permissions,
            degraded,
            vec![
                ToolOperationAvailability::new("list", ready, host_diagnostic.clone()),
                ToolOperationAvailability::new("reset", degraded, Some(reset.clone())),
                ToolOperationAvailability::new("set", ready, host_diagnostic),
            ],
            Some(reset),
        )
    }

    pub async fn run_environment_adb(
        &self,
        arguments: Vec<String>,
        operation: &str,
        context: &ToolSessionContext,
        output_limit_bytes: usize,
        require_success: bool,
    ) -> TrailResult<CommandResult> {
        let Some(adb) = &self.adb_executable_path else {
            return Err(self
                .with_environment_details(
                    TrailError::new(
                        TrailErrorCode::CapabilityUnavailable,
                        "ADB is unavailable for this Android Tool operation.",
                    ),
                    operation,
                    context,
                )
                .cause(TrailErrorCode::HostTransportUnavailable));
        };
        let result = match self.run_command(adb, arguments, output_limit_bytes).await {
            Ok(result) => result,
            Err(error) => {
                LOG.debug(
                    "Android environment command execution failed.",
                    &[
                        ("device", LogValue::public(context.device_id().clone())),
                        ("operation", LogValue::private(operation)),
                        ("error.code", LogValue::private(error.code())),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                if error.kind == CommandErrorKind::TimedOut {
                    return Err(self.with_environment_details(
                        TrailError::new(TrailErrorCode::Timeout, "The Android Tool operation exceeded its deadline.")
                            .retryable(true),
                        operation,
                        context,
                    ));
                }
                return Err(self.environment_transport_error(operation, context));
            }
        };
        if require_success && !result.termination.succeeded() {
            LOG.debug(
                "Android environment command returned a failing termination.",
                &[
                    ("device", LogValue::public(context.device_id().clone())),
                    ("operation", LogValue::private(operation)),
                    ("termination", LogValue::private(format_args!("{:?}", result.termination))),
                    ("stderr.bytes", LogValue::public(result.standard_error.len())),
                ],
            );
            return Err(self.environment_transport_error(operation, context));
        }
        Ok(result)
    }

    pub(crate) async fn run_command(
        &self,
        adb: &Path,
        arguments: Vec<String>,
        output_limit_bytes: usize,
    ) -> Result<CommandResult, trail_android::command::CommandError> {
        let mut command = AndroidCommand::new(adb, arguments);
        command.output_limit_bytes = output_limit_bytes;
        let timeout = self.policy.command_timeout.max(Duration::from_nanos(1));
        self.command_runner.run(command, timeout).await
    }

    pub fn environment_unsupported_error(
        &self,
        capability: ToolCapabilityId,
        operation: &str,
        context: &ToolSessionContext,
        message: &str,
    ) -> TrailError {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
            .detail("providerId", self.id())
            .detail("deviceId", context.device_id().as_str())
            .detail("capability", capability.as_str())
            .detail("operation", operation)
    }

    pub async fn verify_environment_boot_fence(
        &self,
        instance: &AndroidRunningInstance,
        operation: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let arguments =
            ["-s", &instance.serial, "shell", "cat", "/proc/sys/kernel/random/boot_id"].map(str::to_owned).to_vec();
        let result =
            self.run_environment_adb(arguments, &format!("{operation}.boot-fence"), context, 4 * 1024, true).await?;
        let actual = result.standard_output.trim().to_lowercase();
        let expected = instance.boot_identity.to_lowercase();
        if actual == expected {
            return Ok(());
        }
        let error =
            TrailError::new(TrailErrorCode::DeviceChanged, "The Android device changed during the Tool operation.")
                .retryable(true)
                .detail("deviceId", context.device_id().as_str())
                .detail("serial", &instance.serial)
                .detail("expectedBootIdentity", expected)
                .detail("actualBootIdentity", actual)
                .detail("operation", operation);
        context.access.invalidate_session(error.clone());
        Err(error)
    }

    pub fn environment_host_unavailable_diagnostic(&self) -> SafeDiagnostic {
        self.host_tool_diagnostic.clone().unwrap_or_else(|| {
            SafeDiagnostic::new(
                "android_adb_unavailable",
                "ADB is unavailable for Android environment Tools.",
                vec![DiagnosticField::new("providerId", self.id())],
            )
        })
    }

    fn environment_transport_error(&self, operation: &str, context: &ToolSessionContext) -> TrailError {
        self.with_environment_details(
            TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "An Android Tool command could not be completed.",
            )
            .retryable(true),
            operation,
            context,
        )
    }

    fn with_environment_details(&self, error: TrailError, operation: &str, context: &ToolSessionContext) -> TrailError {
        error
            .detail("providerId", self.id())
            .detail("deviceId", context.device_id().as_str())
            .detail("operation", operation)
    }
}

/// A connection that does not offer the tool means the tool is not there, not a failure.
fn available(probe: TrailResult<bool>) -> TrailResult<bool> {
    match probe {
        Err(error)
            if error.code == TrailErrorCode::CapabilityUnavailable
                && error.detail_value("capability") == Some("platformConnection") =>
        {
            Ok(false)
        }
        other => other,
    }
}

impl<P: AndroidToolsPlatform> Capabilities for AndroidToolsBacking<P> {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn LogsToolProvider<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn PerformanceToolProvider<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn ClipboardToolProvider>(|| self.clone());
        request.offer::<dyn ReactNativeToolProvider>(|| self.clone());
        request.offer::<dyn PermissionsToolProvider>(|| self.clone());
        request.offer::<dyn PermissionsChangeObserving>(|| self.clone());
        request.offer::<dyn RegionalToolProvider>(|| self.clone());
        request.offer::<dyn AppDataToolProvider<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn AppDataChangeObserving<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn AccessibilityToolProvider>(|| self.clone());
        request.offer::<dyn ScreenReaderToolProvider>(|| self.clone());
        request.offer::<dyn ScreenReaderSpeechChangeObserving>(|| self.clone());
        P::offer(&self, request);
    }
}

#[async_trait]
impl<P: AndroidToolsPlatform> ToolProvider for AndroidToolsBacking<P> {
    fn provider_id(&self) -> &str {
        self.id()
    }

    fn namespace(&self) -> DeviceNamespace {
        self.platform.namespace()
    }

    async fn capabilities(&self, context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        self.validate(context)?;
        self.platform.capabilities(self, context).await
    }
}
