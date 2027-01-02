use std::collections::{HashMap, HashSet};

use async_trait::async_trait;
use trail_android::command::CommandResult;
use trail_android::{AndroidDeviceUser, AndroidRunningInstance, AndroidShell};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    AppPermission, AppPermissionsProviderPayload, PermissionChangeImpact, PermissionContract, PermissionKind,
    PermissionStatus, PermissionsToolProvider, ToolSessionContext,
};

use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};
use crate::text::trim_blanks;

static LOG: Logger = Logger::new(Area::Android, "environment");

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidRuntimePermission {
    pub name: String,
    pub granted: bool,
    pub flags: String,
}

impl AndroidRuntimePermission {
    pub fn new(name: impl Into<String>, granted: bool, flags: impl Into<String>) -> Self {
        Self { name: name.into(), granted, flags: flags.into() }
    }
}

/// The "runtime permissions:" sections of `dumpsys package`.
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidRuntimePermissionParser;

impl AndroidRuntimePermissionParser {
    /// The same permission groups apply to a manifest and a live package inventory.
    pub fn kind(name: &str) -> Option<PermissionKind> {
        native_permission_kind(name)
    }

    pub fn parse(&self, output: &str) -> Vec<AndroidRuntimePermission> {
        let mut permissions = Vec::new();
        let mut seen = HashSet::new();
        let mut in_runtime_section = false;

        for line in output.split('\n') {
            let trimmed = line.trim();
            if trimmed == "runtime permissions:" {
                in_runtime_section = true;
                continue;
            }
            if !in_runtime_section {
                continue;
            }
            let indented = line.chars().next().is_some_and(char::is_whitespace);
            let Some((name, remainder)) = trimmed.split_once(':').filter(|_| indented) else {
                in_runtime_section = false;
                continue;
            };
            let remainder = trim_blanks(remainder);
            let granted = remainder.strip_prefix("granted=").and_then(|value| match value.split(',').next() {
                Some("true") => Some(true),
                Some("false") => Some(false),
                _ => None,
            });
            let Some(granted) = granted.filter(|_| Self::is_safe_native_name(name)) else {
                in_runtime_section = false;
                continue;
            };
            if !seen.insert(name.to_owned()) {
                continue;
            }
            let flags = remainder
                .split_once("flags=[")
                .and_then(|(_, rest)| rest.split_once(']'))
                .map_or("", |(flags, _)| flags);
            permissions.push(AndroidRuntimePermission::new(name, granted, flags));
        }
        permissions
    }

    /// Android can omit a permission from the user's runtime section until it has a grant or flags.
    /// Only consider mapped declarations for apps that use runtime permissions.
    fn missing_declarations<'a>(output: &'a str, runtime: &[AndroidRuntimePermission]) -> Vec<&'a str> {
        let target_sdk =
            output.split_whitespace().find_map(|word| word.strip_prefix("targetSdk=")?.parse::<u32>().ok());
        if !matches!(target_sdk, Some(23..)) {
            return Vec::new();
        }

        let mut lines = output.lines().map(str::trim);
        if !lines.any(|line| line == "requested permissions:") {
            return Vec::new();
        }
        let mut seen: HashSet<&str> = runtime.iter().map(|permission| permission.name.as_str()).collect();
        lines
            .take_while(|line| Self::is_safe_native_name(line))
            .filter(|name| native_permission_kind(name).is_some() && seen.insert(*name))
            .collect()
    }

    /// The one status a permission group reads as.
    pub fn fold(kind: PermissionKind, permissions: &[AndroidRuntimePermission]) -> PermissionStatus {
        if kind == PermissionKind::Location {
            let granted = |suffix: &str| {
                permissions.iter().find(|permission| permission.name.ends_with(suffix)).is_some_and(|p| p.granted)
            };
            if granted("ACCESS_BACKGROUND_LOCATION") {
                return PermissionStatus::GrantedAlways;
            }
            if granted("ACCESS_FINE_LOCATION") {
                return PermissionStatus::Granted;
            }
            if granted("ACCESS_COARSE_LOCATION") {
                return PermissionStatus::GrantedApproximate;
            }
            let statuses: Vec<_> = permissions.iter().map(Self::native_status).collect();
            if statuses.iter().all(|status| *status == PermissionStatus::NotDetermined) {
                return PermissionStatus::NotDetermined;
            }
            if statuses.contains(&PermissionStatus::Denied) {
                return PermissionStatus::Denied;
            }
            return PermissionStatus::NotDetermined;
        }

        let statuses: HashSet<_> = permissions.iter().map(Self::native_status).collect();
        if statuses.len() == 1
            && let Some(status) = statuses.iter().next()
        {
            return *status;
        }
        if statuses.contains(&PermissionStatus::Granted) {
            return PermissionStatus::Mixed;
        }
        // denied + not-determined means the user has denied at least part of this group.
        PermissionStatus::Denied
    }

    pub(crate) fn is_safe_native_name(value: &str) -> bool {
        !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-._".contains(&byte))
    }

    fn native_status(permission: &AndroidRuntimePermission) -> PermissionStatus {
        if permission.granted {
            return PermissionStatus::Granted;
        }
        let denied_flags = ["USER_SET", "USER_FIXED", "POLICY_FIXED", "SYSTEM_FIXED"];
        if denied_flags.iter().any(|flag| permission.flags.contains(flag)) {
            PermissionStatus::Denied
        } else {
            PermissionStatus::NotDetermined
        }
    }
}

fn native_permission_kind(name: &str) -> Option<PermissionKind> {
    use PermissionKind::*;
    Some(match name {
        "android.permission.ACCESS_FINE_LOCATION"
        | "android.permission.ACCESS_COARSE_LOCATION"
        | "android.permission.ACCESS_BACKGROUND_LOCATION" => Location,
        "android.permission.CAMERA" => Camera,
        "android.permission.RECORD_AUDIO" => Microphone,
        "android.permission.READ_MEDIA_IMAGES"
        | "android.permission.READ_MEDIA_VIDEO"
        | "android.permission.READ_MEDIA_VISUAL_USER_SELECTED" => Photos,
        "android.permission.READ_MEDIA_AUDIO" => MediaLibrary,
        "android.permission.READ_EXTERNAL_STORAGE" | "android.permission.WRITE_EXTERNAL_STORAGE" => Storage,
        "android.permission.POST_NOTIFICATIONS" => Notifications,
        "android.permission.READ_CONTACTS"
        | "android.permission.WRITE_CONTACTS"
        | "android.permission.GET_ACCOUNTS" => Contacts,
        "android.permission.READ_CALENDAR" | "android.permission.WRITE_CALENDAR" => Calendar,
        "android.permission.BODY_SENSORS" | "android.permission.BODY_SENSORS_BACKGROUND" => Sensors,
        "android.permission.ACTIVITY_RECOGNITION" => Motion,
        "android.permission.READ_PHONE_STATE"
        | "android.permission.READ_PHONE_NUMBERS"
        | "android.permission.CALL_PHONE"
        | "android.permission.READ_CALL_LOG"
        | "android.permission.WRITE_CALL_LOG"
        | "android.permission.ADD_VOICEMAIL"
        | "android.permission.USE_SIP"
        | "android.permission.ANSWER_PHONE_CALLS"
        | "android.permission.ACCEPT_HANDOVER" => Phone,
        "android.permission.SEND_SMS"
        | "android.permission.RECEIVE_SMS"
        | "android.permission.READ_SMS"
        | "android.permission.RECEIVE_WAP_PUSH"
        | "android.permission.RECEIVE_MMS" => Sms,
        "android.permission.BLUETOOTH_SCAN"
        | "android.permission.BLUETOOTH_ADVERTISE"
        | "android.permission.BLUETOOTH_CONNECT"
        | "android.permission.NEARBY_WIFI_DEVICES"
        | "android.permission.UWB_RANGING" => NearbyDevices,
        _ => return None,
    })
}

struct Catalog {
    payload: AppPermissionsProviderPayload,
    groups: HashMap<PermissionKind, Vec<AndroidRuntimePermission>>,
    runtime_permissions: Vec<AndroidRuntimePermission>,
}

#[async_trait]
impl<P: AndroidToolsPlatform> PermissionsToolProvider for AndroidToolsBacking<P> {
    async fn list_permissions(
        &self,
        bundle_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        PermissionContract::validate(bundle_id)?;
        self.validate(context)?;
        let instance = self.require_instance(context).await?;
        Ok(self.read_permission_catalog(bundle_id, &instance, context).await?.payload)
    }

    async fn set_permission(
        &self,
        bundle_id: &str,
        kind: PermissionKind,
        status: PermissionStatus,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        PermissionContract::validate(bundle_id)?;
        self.validate(context)?;
        let instance = self.require_instance(context).await?;
        let current = self.read_permission_catalog(bundle_id, &instance, context).await?;
        let refused = |code, message: &str| {
            TrailError::new(code, message).detail("bundleId", bundle_id).detail("kind", kind.as_str())
        };
        if kind == PermissionKind::Unknown {
            return Err(refused(
                TrailErrorCode::InvalidArgument,
                "Unmapped Android runtime permissions are read-only through this contract.",
            ));
        }
        let permission = current.payload.permissions.iter().find(|permission| permission.kind == kind);
        let natives = current.groups.get(&kind).filter(|natives| !natives.is_empty());
        let (Some(permission), Some(natives)) = (permission, natives) else {
            return Err(refused(
                TrailErrorCode::TargetNotFound,
                "The application does not declare the requested Android permission group.",
            ));
        };
        if !permission.settable_statuses.contains(&status) {
            return Err(refused(
                TrailErrorCode::InvalidArgument,
                "The permission does not accept the requested state on Android.",
            )
            .detail("status", status.as_str()));
        }

        self.apply_permission(bundle_id, kind, status, natives, &instance, context).await?;
        Ok(self.read_permission_catalog(bundle_id, &instance, context).await?.payload)
    }

    async fn reset_permissions(
        &self,
        bundle_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        PermissionContract::validate(bundle_id)?;
        self.validate(context)?;
        let instance = self.require_instance(context).await?;
        let current = self.read_permission_catalog(bundle_id, &instance, context).await?;

        for permission in &current.runtime_permissions {
            if native_permission_kind(&permission.name).is_none() {
                continue;
            }
            let name = permission.name.as_str();
            let reset = async {
                self.run_permission_adb(
                    &["pm", "revoke", bundle_id, name],
                    "permissions.reset.revoke",
                    &instance,
                    context,
                    PERMISSION_OUTPUT_LIMIT,
                )
                .await?;
                self.run_permission_adb(
                    &["pm", "clear-permission-flags", bundle_id, name, "user-set", "user-fixed"],
                    "permissions.reset.clear-flags",
                    &instance,
                    context,
                    PERMISSION_OUTPUT_LIMIT,
                )
                .await
            };
            // Hard-restricted and non-revocable permissions are expected on some API levels.
            // Reset is intentionally best-effort per native permission, but never silent.
            if let Err(error) = reset.await {
                debug_permission_failure(
                    "Could not reset one Android runtime permission; continuing with the catalog.",
                    bundle_id,
                    name,
                    &error,
                    context,
                );
            }
        }

        Ok(self.read_permission_catalog(bundle_id, &instance, context).await?.payload)
    }
}

const PERMISSION_OUTPUT_LIMIT: usize = 256 * 1024;

fn debug_permission_failure(
    message: &'static str,
    bundle_id: &str,
    permission: &str,
    error: &TrailError,
    context: &ToolSessionContext,
) {
    LOG.debug(
        message,
        &[
            ("device", LogValue::public(context.device_id().clone())),
            ("app", LogValue::hash(bundle_id)),
            ("permission", LogValue::private(permission)),
            ("cause", LogValue::error(error)),
        ],
    );
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    async fn read_permission_catalog(
        &self,
        bundle_id: &str,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<Catalog> {
        let result = self
            .run_permission_adb(
                &["dumpsys", "package", bundle_id],
                "permissions.list",
                instance,
                context,
                8 * 1024 * 1024,
            )
            .await?;
        let runtime = AndroidRuntimePermissionParser.parse(&result.standard_output);
        let missing = AndroidRuntimePermissionParser::missing_declarations(&result.standard_output, &runtime);
        let mut declared = Vec::new();
        if !missing.is_empty() {
            // A manifest can name permissions that do not exist on this Android version.
            // Without -g the package manager can return only ungrouped permissions.
            let dangerous = self
                .run_permission_adb(
                    &["pm", "list", "permissions", "-d", "-g"],
                    "permissions.list",
                    instance,
                    context,
                    PERMISSION_OUTPUT_LIMIT,
                )
                .await?;
            let supported: HashSet<_> =
                dangerous.standard_output.lines().filter_map(|line| line.trim().strip_prefix("permission:")).collect();
            declared.extend(
                missing
                    .into_iter()
                    .filter(|name| supported.contains(name))
                    .map(|name| AndroidRuntimePermission::new(name, false, "")),
            );
        }
        self.verify_environment_boot_fence(instance, "permissions.list", context).await?;
        if runtime.is_empty() && declared.is_empty() {
            return Ok(Catalog {
                payload: AppPermissionsProviderPayload::new(
                    bundle_id,
                    Vec::new(),
                    Some(
                        "The application declares no Android runtime permissions (targetSdk < 23 or it is not installed)."
                            .to_owned(),
                    ),
                ),
                groups: HashMap::new(),
                runtime_permissions: Vec::new(),
            });
        }

        let mut groups: HashMap<PermissionKind, Vec<AndroidRuntimePermission>> = HashMap::new();
        let mut unknown = Vec::new();
        for permission in runtime.iter().chain(&declared) {
            match native_permission_kind(&permission.name) {
                Some(kind) => groups.entry(kind).or_default().push(permission.clone()),
                None => unknown.push(permission.clone()),
            }
        }

        let mut permissions: Vec<_> = groups
            .iter()
            .map(|(kind, natives)| {
                let settable = settable_statuses(*kind, natives);
                let status = AndroidRuntimePermissionParser::fold(*kind, natives);
                let impacts = permission_impacts(status, &settable);
                AppPermission::new(
                    *kind,
                    status,
                    settable,
                    natives.iter().map(|native| native.name.clone()).collect(),
                    impacts,
                    None,
                )
            })
            .collect();
        permissions.extend(unknown.into_iter().map(|permission| {
            AppPermission::new(
                PermissionKind::Unknown,
                AndroidRuntimePermissionParser::fold(PermissionKind::Unknown, std::slice::from_ref(&permission)),
                Vec::new(),
                vec![permission.name],
                HashMap::new(),
                Some("This unmapped Android runtime permission is read-only through this contract.".to_owned()),
            )
        }));
        Ok(Catalog {
            payload: AppPermissionsProviderPayload::new(bundle_id, permissions, None),
            groups,
            runtime_permissions: runtime,
        })
    }

    async fn apply_permission(
        &self,
        bundle_id: &str,
        kind: PermissionKind,
        status: PermissionStatus,
        natives: &[AndroidRuntimePermission],
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let mut ordered: Vec<_> = natives.iter().collect();
        ordered.sort_by_key(|permission| permission.name.contains("BACKGROUND"));

        let mut applied = 0;
        for permission in ordered {
            let name = permission.name.as_str();
            let is_fine = name.ends_with("ACCESS_FINE_LOCATION");
            let is_background = name.ends_with("ACCESS_BACKGROUND_LOCATION");
            let grant: &[&str] = &["pm", "grant", bundle_id, name];
            let revoke: &[&str] = &["pm", "revoke", bundle_id, name];
            let user_fixed: &[&str] = &["pm", "set-permission-flags", bundle_id, name, "user-fixed"];
            let clear: &[&str] = &["pm", "clear-permission-flags", bundle_id, name, "user-set", "user-fixed"];
            let commands = match status {
                PermissionStatus::Granted => vec![if is_background { revoke } else { grant }],
                PermissionStatus::GrantedAlways => vec![grant],
                PermissionStatus::GrantedApproximate => {
                    vec![if is_fine || is_background { revoke } else { grant }]
                }
                PermissionStatus::Denied => vec![revoke, user_fixed],
                PermissionStatus::NotDetermined => vec![revoke, clear],
                PermissionStatus::GrantedWhileUsing
                | PermissionStatus::GrantedLimited
                | PermissionStatus::Mixed
                | PermissionStatus::Unknown => {
                    return Err(TrailError::new(
                        TrailErrorCode::InvalidArgument,
                        "The requested permission state is not settable on Android.",
                    )
                    .detail("kind", kind.as_str())
                    .detail("status", status.as_str()));
                }
            };

            let attempt = async {
                for command in commands {
                    self.run_permission_adb(command, "permissions.set", instance, context, PERMISSION_OUTPUT_LIMIT)
                        .await?;
                }
                TrailResult::Ok(())
            };
            match attempt.await {
                Ok(()) => applied += 1,
                // Android permission groups may include hard-restricted natives: the group succeeds
                // in part, and the cause stays in debug telemetry.
                Err(error) => debug_permission_failure(
                    "Could not mutate one Android runtime permission; continuing with its group.",
                    bundle_id,
                    name,
                    &error,
                    context,
                ),
            }
        }

        if applied > 0 {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "No native permission in the requested Android group could be changed.",
        )
        .detail("bundleId", bundle_id)
        .detail("kind", kind.as_str())
        .detail("status", status.as_str()))
    }

    async fn run_permission_adb(
        &self,
        shell_arguments: &[&str],
        operation: &str,
        instance: &AndroidRunningInstance,
        context: &ToolSessionContext,
        output_limit_bytes: usize,
    ) -> TrailResult<CommandResult> {
        let mut words: Vec<String> = shell_arguments.iter().map(|word| (*word).to_owned()).collect();
        // `pm grant|revoke|set-permission-flags|clear-permission-flags` act on a user; without
        // `--user` they take the shell's own, which a second user (Secure Folder, a work profile)
        // makes a forbidden one. The flag goes right after the subcommand.
        if words.len() > 1
            && words[0] == "pm"
            && ["grant", "revoke", "set-permission-flags", "clear-permission-flags"].contains(&words[1].as_str())
            && let Some(adb) = self.adb_executable_path()
        {
            let user = AndroidDeviceUser::resolve(adb, &instance.serial, &self.command_runner).await;
            words.splice(2..2, user.arguments());
        }
        // Every word is data (bundle id, permission name from the device's own dump): one shell
        // word each, quoted unless it holds nothing a shell reads.
        let mut arguments = vec!["-s".to_owned(), instance.serial.clone(), "shell".to_owned()];
        arguments.extend(words.iter().map(|word| AndroidShell::quote_unless_plain(word)));
        self.run_environment_adb(arguments, operation, context, output_limit_bytes, true).await
    }
}

fn settable_statuses(kind: PermissionKind, permissions: &[AndroidRuntimePermission]) -> Vec<PermissionStatus> {
    use PermissionStatus::*;
    match kind {
        PermissionKind::Unknown => Vec::new(),
        PermissionKind::Location => {
            let has = |suffix: &str| permissions.iter().any(|permission| permission.name.ends_with(suffix));
            let mut statuses = vec![NotDetermined, Denied];
            if has("ACCESS_COARSE_LOCATION") {
                statuses.push(GrantedApproximate);
            }
            statuses.push(Granted);
            if has("ACCESS_BACKGROUND_LOCATION") {
                statuses.push(GrantedAlways);
            }
            statuses
        }
        _ => vec![NotDetermined, Denied, Granted],
    }
}

fn permission_impacts(
    current: PermissionStatus,
    targets: &[PermissionStatus],
) -> HashMap<PermissionStatus, PermissionChangeImpact> {
    use PermissionStatus::*;
    targets
        .iter()
        .map(|&target| {
            let keeps_the_process = current == target
                || !is_granted_like(current)
                || (current == GrantedApproximate && matches!(target, Granted | GrantedAlways))
                || (matches!(current, Granted | GrantedWhileUsing) && target == GrantedAlways);
            let impact =
                if keeps_the_process { PermissionChangeImpact::None } else { PermissionChangeImpact::AppRestart };
            (target, impact)
        })
        .collect()
}

fn is_granted_like(status: PermissionStatus) -> bool {
    use PermissionStatus::*;
    matches!(status, Granted | GrantedWhileUsing | GrantedAlways | GrantedApproximate | GrantedLimited | Mixed)
}
