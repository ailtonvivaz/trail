//! What an unfinished change puts back on the device. The undo runs when the change fails and when
//! its caller gives up (the future is dropped), in a task of its own that keeps the device's
//! transaction until it ends.

use std::collections::BTreeSet;
use std::sync::Arc;

use tokio::sync::OwnedMutexGuard;
use trail_android::AndroidRunningInstance;
use trail_base::run_to_completion;
use trail_logging::LogValue;

use super::LOG;
use super::android_network_certificate_authority::CaChanges;
use super::android_network_device::AndroidNetworkDevice;

/// The proxy to put back, and the operation that failed.
pub(super) struct ProxyRestore {
    pub(super) previous: Option<String>,
    pub(super) operation: &'static str,
}

#[derive(Default)]
pub(super) struct Changes {
    pub(super) proxy: Option<ProxyRestore>,
    pub(super) ca: CaChanges,
}

/// One device transaction and the changes it has not committed.
pub(super) struct Rollback {
    device: Arc<AndroidNetworkDevice>,
    instance: AndroidRunningInstance,
    pub(super) changes: Changes,
    transaction: Option<OwnedMutexGuard<()>>,
}

impl Rollback {
    pub(super) fn new(
        device: Arc<AndroidNetworkDevice>,
        instance: AndroidRunningInstance,
        transaction: OwnedMutexGuard<()>,
    ) -> Self {
        Self { device, instance, changes: Changes::default(), transaction: Some(transaction) }
    }

    /// The changes stay; the transaction ends when `self` is dropped.
    pub(super) fn commit(mut self) {
        self.changes = Changes::default();
    }

    pub(super) async fn undo(mut self) {
        if let Some(work) = self.take_work() {
            run_to_completion(work).await;
        }
    }

    fn take_work(&mut self) -> Option<impl Future<Output = ()> + Send + 'static + use<>> {
        let changes = std::mem::take(&mut self.changes);
        let ca = &changes.ca;
        if changes.proxy.is_none()
            && ca.provisioning.is_none()
            && ca.mounting_application.is_none()
            && ca.provisioned.is_none()
        {
            return None;
        }
        let device = self.device.clone();
        let instance = self.instance.clone();
        let transaction = self.transaction.take();
        Some(async move {
            undo_changes(&device, &instance, changes).await;
            drop(transaction);
        })
    }
}

impl Drop for Rollback {
    fn drop(&mut self) {
        let Some(work) = self.take_work() else { return };
        match tokio::runtime::Handle::try_current() {
            // Detached on purpose: the restore has to finish with nobody waiting for it.
            Ok(runtime) => drop(runtime.spawn(work)),
            Err(error) => LOG.debug(
                "Android Network rollback could not run outside the runtime",
                &[("error", LogValue::error(&error))],
            ),
        }
    }
}

async fn undo_changes(device: &AndroidNetworkDevice, instance: &AndroidRunningInstance, changes: Changes) {
    let Changes { proxy, ca } = changes;
    if let Some(pending) = ca.provisioning
        && boot_matches(device, instance, "network.ca-provision-rollback").await
    {
        device
            .unmount_certificate_authority(
                pending.target_directory,
                &pending.namespaces,
                pending.global,
                true,
                instance,
            )
            .await;
    }
    if let Some(pending) = ca.mounting_application
        && boot_matches(device, instance, "network.ca-application-rollback").await
    {
        device
            .unmount_certificate_authority(pending.target_directory, &pending.namespaces, false, false, instance)
            .await;
    }
    if let Some(restore) = proxy
        && boot_matches(device, instance, restore.operation).await
    {
        restore_proxy(device, instance, restore.previous).await;
    }
    let Some(mutation) = ca.provisioned else { return };
    let additional = ca.application_namespaces;
    if mutation.installed_new_store {
        let namespaces: Vec<String> =
            mutation.mounted_namespaces.into_iter().chain(additional).collect::<BTreeSet<_>>().into_iter().collect();
        if boot_matches(device, instance, "network.configure-ca-rollback").await {
            device.unmount_certificate_authority(mutation.target_directory, &namespaces, true, true, instance).await;
        }
    } else if !additional.is_empty() && boot_matches(device, instance, "network.configure-app-ca-rollback").await {
        device.unmount_certificate_authority(mutation.target_directory, &additional, false, false, instance).await;
    }
}

async fn restore_proxy(device: &AndroidNetworkDevice, instance: &AndroidRunningInstance, previous: Option<String>) {
    let restored = match previous {
        Some(value) => device.put_proxy(&value, instance).await,
        None => {
            let arguments = ["shell", "settings", "delete", "global", "http_proxy"];
            device.adb(instance, &arguments, "network.rollback-proxy").await.map(drop)
        }
    };
    if let Err(error) = restored {
        LOG.debug(
            "Android global proxy rollback failed",
            &[("device", LogValue::public(instance.device_id.clone())), ("error", LogValue::error(&error))],
        );
    }
}

/// Nothing is restored on a boot other than the one that was changed.
async fn boot_matches(device: &AndroidNetworkDevice, instance: &AndroidRunningInstance, operation: &str) -> bool {
    match device.require_boot_fence(instance, operation).await {
        Ok(()) => true,
        Err(error) => {
            LOG.debug(
                "Skipped Android Network rollback because the original Emulator boot could not be confirmed",
                &[
                    ("device", LogValue::public(instance.device_id.clone())),
                    ("operation", LogValue::private(operation)),
                    ("error", LogValue::error(&error)),
                ],
            );
            false
        }
    }
}
