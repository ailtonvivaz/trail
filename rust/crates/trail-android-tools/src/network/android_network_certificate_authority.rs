//! Trail's certificate authority in the device's system store: a bind mount over the store, in the
//! global and the zygote mount namespaces, that lasts until the emulator boot ends.

use std::sync::Arc;

use trail_android::command::{AndroidCommand, CommandResult};
use trail_android::{AndroidRunningInstance, AndroidShell};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use super::LOG;
use super::android_network_device::{AndroidNetworkDevice, transport_error};

pub(super) const STAGING_DIRECTORY: &str = "/data/local/tmp/trail-cacerts";
const SECURITY_CONTEXT: &str = "u:object_r:system_security_cacerts_file:s0";
const SUBJECT_HASH_SOURCE: &str = "openssl subject_hash_old";

/// The store's file name of a certificate, when something other than OpenSSL computes it.
pub type AndroidCertificateFileNameResolver = Arc<dyn Fn(&str) -> TrailResult<String> + Send + Sync>;

/// The store a configuration uses, and what mounting it changed.
#[derive(Debug, Clone)]
pub(super) struct CaMutation {
    pub(super) target_directory: &'static str,
    pub(super) target: String,
    pub(super) mounted_namespaces: Vec<String>,
    pub(super) installed_new_store: bool,
}

/// Mounts made by a step that has not finished: what is undone when it does not.
#[derive(Debug, Clone)]
pub(super) struct PendingMounts {
    pub(super) target_directory: &'static str,
    pub(super) namespaces: Vec<String>,
    pub(super) global: bool,
}

#[derive(Debug, Default)]
pub(super) struct CaChanges {
    /// A new store being provisioned.
    pub(super) provisioning: Option<PendingMounts>,
    /// The store being mounted in the running app's namespaces.
    pub(super) mounting_application: Option<PendingMounts>,
    /// The store the configuration uses.
    pub(super) provisioned: Option<CaMutation>,
    pub(super) application_namespaces: Vec<String>,
}

pub(super) fn interception_mechanism(api_level: u32) -> &'static str {
    match api_level {
        0..24 => "android-user-ca",
        24..=33 => "android-system-ca",
        _ => "android-apex-nsenter",
    }
}

fn store_directory(api_level: u32) -> &'static str {
    if api_level >= 34 { "/apex/com.android.conscrypt/cacerts" } else { "/system/etc/security/cacerts" }
}

pub(super) fn require_supported_image(image_flavor: &str, instance: &AndroidRunningInstance) -> TrailResult<()> {
    if !image_flavor.to_lowercase().contains("play") {
        return Ok(());
    }
    Err(TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "Android Network interception requires a google_apis/userdebug image; Google Play images block ADB root.",
    )
    .detail("deviceId", instance.device_id.as_str())
    .detail("imageFlavor", image_flavor))
}

fn root_unavailable(instance: &AndroidRunningInstance) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "Android Network CA provisioning requires effective ADB root; use a google_apis/userdebug AVD instead of a \
         Google Play/user image.",
    )
    .detail("deviceId", instance.device_id.as_str())
    .detail("requiredImage", "google_apis/userdebug")
}

fn mount_in_namespace(pid: &str, target_directory: &str) -> String {
    format!("nsenter --mount=/proc/{pid}/ns/mnt -- mount -o bind '{STAGING_DIRECTORY}' '{target_directory}'")
}

async fn openssl_file_name(device: &AndroidNetworkDevice, certificate_path: &str) -> TrailResult<String> {
    let arguments = ["x509", "-inform", "PEM", "-subject_hash_old", "-in", certificate_path, "-noout"];
    let mut command = AndroidCommand::new("openssl", arguments);
    command.output_limit_bytes = 64 * 1024;
    let result: CommandResult = device.run(command).await.map_err(|error| {
        LOG.debug("Android CA subject hash could not be computed", &[("error", LogValue::error(&error))]);
        TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The Android certificate filename could not be computed.",
        )
        .retryable(true)
        .detail("source", SUBJECT_HASH_SOURCE)
    })?;
    let hash = result.standard_output.split(['\n', '\r']).find(|line| !line.is_empty()).map(str::trim);
    match hash {
        Some(hash)
            if result.termination.succeeded()
                && !hash.is_empty()
                && hash.bytes().all(|byte| byte.is_ascii_hexdigit()) =>
        {
            Ok(format!("{hash}.0"))
        }
        _ => Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "OpenSSL returned an invalid Android CA subject hash.",
        )
        .retryable(true)
        .detail("source", SUBJECT_HASH_SOURCE)),
    }
}

impl AndroidNetworkDevice {
    async fn ensure_adb_root(&self, instance: &AndroidRunningInstance) -> TrailResult<()> {
        let root = self.run(self.adb_command(instance, &["root"])).await.map_err(|error| {
            LOG.debug(
                "ADB root command could not be executed for Android Network",
                &[("device", LogValue::public(instance.device_id.clone())), ("error", LogValue::error(&error))],
            );
            transport_error("network.adb-root", instance)
        })?;
        if !root.termination.succeeded() {
            LOG.debug(
                "ADB root is unavailable for Android Network",
                &[("device", LogValue::public(instance.device_id.clone()))],
            );
            return Err(root_unavailable(instance));
        }
        self.adb(instance, &["wait-for-device"], "network.adb-root-wait").await?;
        let identity = self.adb(instance, &["shell", "id"], "network.adb-root-identity").await?;
        if !identity.standard_output.contains("uid=0(root)") {
            return Err(root_unavailable(instance));
        }
        self.require_boot_fence(instance, "network.adb-root").await
    }

    /// Records the resulting store in `changes.provisioned`, and what a provisioning that does not
    /// finish has mounted in `changes.provisioning`.
    pub(super) async fn ensure_certificate_authority(
        &self,
        certificate_path: &str,
        api_level: u32,
        resolver: Option<&AndroidCertificateFileNameResolver>,
        instance: &AndroidRunningInstance,
        changes: &mut CaChanges,
    ) -> TrailResult<String> {
        self.ensure_adb_root(instance).await?;
        let file_name = match resolver {
            Some(resolve) => resolve(certificate_path)?,
            None => openssl_file_name(self, certificate_path).await?,
        };
        let target_directory = store_directory(api_level);
        let target = format!("{target_directory}/{file_name}");
        if self.ca_is_visible_in_zygotes(&target, instance).await? {
            changes.provisioned = Some(CaMutation {
                target_directory,
                target: target.clone(),
                mounted_namespaces: Vec::new(),
                installed_new_store: false,
            });
            return Ok(target);
        }

        let zygotes = self.zygote_pids(instance).await?;
        if zygotes.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "Android Network CA provisioning requires a live zygote mount namespace.",
            )
            .retryable(true)
            .detail("deviceId", instance.device_id.as_str())
            .detail("operation", "network.zygote-pids"));
        }

        let pending =
            changes.provisioning.insert(PendingMounts { target_directory, namespaces: Vec::new(), global: false });
        let stage = format!(
            "rm -rf '{STAGING_DIRECTORY}' && mkdir -p '{STAGING_DIRECTORY}' && cp '{target_directory}'/* \
             '{STAGING_DIRECTORY}'/ 2>/dev/null || true"
        );
        self.shell_script(&stage, "network.ca-stage", instance).await?;
        let staged_file = format!("{STAGING_DIRECTORY}/{file_name}");
        self.adb(instance, &["push", certificate_path, &staged_file], "network.ca-push").await?;
        let permissions =
            format!("chmod 644 '{STAGING_DIRECTORY}'/* && chown root:root '{STAGING_DIRECTORY}'/* 2>/dev/null || true");
        self.shell_script(&permissions, "network.ca-permissions", instance).await?;
        let label = format!("chcon -R '{SECURITY_CONTEXT}' '{STAGING_DIRECTORY}' 2>/dev/null || true");
        self.shell_script(&label, "network.ca-selinux", instance).await?;
        let mount = format!("mount -o bind '{STAGING_DIRECTORY}' '{target_directory}'");
        self.shell_script(&mount, "network.ca-mount-global", instance).await?;
        pending.global = true;

        for pid in &zygotes {
            let script = mount_in_namespace(pid, target_directory);
            self.shell_script(&script, "network.ca-mount-zygote", instance).await?;
            pending.namespaces.push(pid.clone());
        }

        if !self.path_exists(&target, instance).await? {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Trail CA did not become visible in the Android system store.",
            )
            .detail("deviceId", instance.device_id.as_str())
            .detail("apiLevel", api_level.to_string()));
        }
        let mounted_namespaces = std::mem::take(&mut pending.namespaces);
        changes.provisioning = None;
        changes.provisioned = Some(CaMutation {
            target_directory,
            target: target.clone(),
            mounted_namespaces,
            installed_new_store: true,
        });
        Ok(target)
    }

    pub(super) async fn mount_in_application_namespaces(
        &self,
        target_directory: &'static str,
        pids: &[String],
        instance: &AndroidRunningInstance,
        changes: &mut CaChanges,
    ) -> TrailResult<()> {
        let pending = changes.mounting_application.insert(PendingMounts {
            target_directory,
            namespaces: Vec::new(),
            global: false,
        });
        for pid in pids {
            let script = mount_in_namespace(pid, target_directory);
            self.shell_script(&script, "network.ca-mount-application", instance).await?;
            pending.namespaces.push(pid.clone());
        }
        changes.application_namespaces = std::mem::take(&mut pending.namespaces);
        changes.mounting_application = None;
        Ok(())
    }

    async fn path_exists(&self, path: &str, instance: &AndroidRunningInstance) -> TrailResult<bool> {
        let command = self.shell_command(instance, &format!("[ -e {} ]", AndroidShell::quote(path)));
        let result = self.run_allowing_native_failure(command, "network.ca-path-exists", instance).await?;
        Ok(result.termination.succeeded())
    }

    pub(super) async fn ca_is_visible_in_zygotes(
        &self,
        target: &str,
        instance: &AndroidRunningInstance,
    ) -> TrailResult<bool> {
        if !self.path_exists(target, instance).await? {
            return Ok(false);
        }
        let pids = self.zygote_pids(instance).await?;
        if pids.is_empty() {
            return Ok(false);
        }
        self.ca_is_visible(target, &pids, instance).await
    }

    pub(super) async fn ca_is_visible(
        &self,
        target: &str,
        pids: &[String],
        instance: &AndroidRunningInstance,
    ) -> TrailResult<bool> {
        for pid in pids {
            let script = format!("nsenter --mount=/proc/{pid}/ns/mnt -- ls {}", AndroidShell::quote(target));
            let command = self.shell_command(instance, &script);
            let result = self.run_allowing_native_failure(command, "network.ca-namespace-probe", instance).await?;
            if !result.termination.succeeded() {
                return Ok(false);
            }
        }
        Ok(true)
    }

    pub(super) async fn unmount_certificate_authority(
        &self,
        target_directory: &str,
        namespaces: &[String],
        unmount_global: bool,
        remove_staging: bool,
        instance: &AndroidRunningInstance,
    ) {
        for pid in namespaces {
            let script =
                format!("nsenter --mount=/proc/{pid}/ns/mnt -- umount '{target_directory}' 2>/dev/null || true");
            self.best_effort_shell_script(&script, "network.rollback-ca-namespace", instance).await;
        }
        if unmount_global {
            let script = format!("umount '{target_directory}' 2>/dev/null || true");
            self.best_effort_shell_script(&script, "network.rollback-ca-global", instance).await;
        }
        if remove_staging {
            let script = format!("rm -rf '{STAGING_DIRECTORY}'");
            self.best_effort_shell_script(&script, "network.rollback-ca-staging", instance).await;
        }
    }
}
