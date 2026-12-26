//! Owns the Emulator's global proxy and certificate authority mounts for all Tool Sessions.
//!
//! Android exposes these settings at device scope, not process scope, so there is one explicit
//! owner per AVD and a stale Session generation is refused before native state is touched.
//! Configure, clear and probe of one device run one at a time, in the order they asked; different
//! devices do not block each other.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use tokio::sync::OwnedMutexGuard;
use trail_android::AndroidRunningInstance;
use trail_android::command::SharedCommandRunner;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_network::{
    NetworkProxyConfiguration, NetworkProxyConfigurationPayload, NetworkProxyProbePayload, NetworkProxyProbeRequest,
};

use super::android_network_certificate_authority::{
    AndroidCertificateFileNameResolver, interception_mechanism, require_supported_image,
};
use super::android_network_device::AndroidNetworkDevice;
use super::android_network_rollback::{ProxyRestore, Rollback};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidNetworkOwnerIdentity {
    pub session_id: String,
    pub generation: u64,
}

impl AndroidNetworkOwnerIdentity {
    pub fn new(session_id: impl Into<String>, generation: u64) -> Self {
        Self { session_id: session_id.into(), generation }
    }
}

#[derive(Debug, Clone)]
struct ActiveNetworkState {
    owner: AndroidNetworkOwnerIdentity,
    serial: String,
    boot_identity: String,
    proxy: String,
    traffic_id: String,
    application_id: String,
    ca_target: Option<String>,
}

#[derive(Default)]
struct Ownership {
    active: HashMap<DeviceId, ActiveNetworkState>,
    released: HashMap<DeviceId, AndroidNetworkOwnerIdentity>,
}

#[derive(Default)]
struct DeviceGate {
    lock: Arc<tokio::sync::Mutex<()>>,
    #[cfg(test)]
    waiting: Arc<std::sync::atomic::AtomicUsize>,
}

pub struct AndroidNetworkCoordinator {
    device: Arc<AndroidNetworkDevice>,
    resolver: Option<AndroidCertificateFileNameResolver>,
    ownership: Mutex<Ownership>,
    gates: Mutex<HashMap<DeviceId, DeviceGate>>,
}

impl AndroidNetworkCoordinator {
    pub fn new(adb_path: impl Into<PathBuf>, command_runner: SharedCommandRunner, timeout: Duration) -> Self {
        let timeout = timeout.max(Duration::from_nanos(1));
        Self {
            device: Arc::new(AndroidNetworkDevice { adb_path: adb_path.into(), command_runner, timeout }),
            resolver: None,
            ownership: Mutex::default(),
            gates: Mutex::default(),
        }
    }

    /// Replaces OpenSSL as what names a certificate in the device's store.
    pub fn with_certificate_file_name_resolver(mut self, resolver: AndroidCertificateFileNameResolver) -> Self {
        self.resolver = Some(resolver);
        self
    }

    /// Makes adb root, which a certificate needs. The first time in a boot adbd restarts and every
    /// connection to the device closes, the Runner's too: true then. An image without root is left
    /// for `configure` to refuse.
    pub async fn prepare(&self, instance: &AndroidRunningInstance) -> TrailResult<bool> {
        let _transaction = self.begin_transaction(&instance.device_id).await;
        let image_flavor = self.device.image_flavor_best_effort(instance).await;
        if require_supported_image(&image_flavor, instance).is_err() || self.device.is_adb_root(instance).await? {
            return Ok(false);
        }
        self.device.ensure_adb_root(instance).await?;
        Ok(true)
    }

    /// Points the device at the proxy and, with a certificate, installs it. `confirm_instance` runs
    /// last: ownership is published only when the Session still rides this instance. On failure,
    /// or when this future is dropped, the device gets back what it had.
    pub async fn configure(
        &self,
        instance: &AndroidRunningInstance,
        owner: AndroidNetworkOwnerIdentity,
        request: &NetworkProxyConfiguration,
        confirm_instance: impl Future<Output = TrailResult<()>> + Send,
    ) -> TrailResult<NetworkProxyConfigurationPayload> {
        let transaction = self.begin_transaction(&instance.device_id).await;
        self.validate_claim(&owner, &instance.device_id)?;
        let device = &self.device;
        let api_level = device.api_level(instance).await?;
        let mechanism = interception_mechanism(api_level);
        let requires_relaunch_by_default = api_level >= 24;
        let proxy = format!("{}:{}", request.host, request.port);

        if request.ca_certificate_path.is_some() {
            let image_flavor = device.image_flavor_best_effort(instance).await;
            require_supported_image(&image_flavor, instance)?;
        }

        let previous = device.read_proxy(instance).await?;
        let mut rollback = Rollback::new(self.device.clone(), instance.clone(), transaction);
        rollback.changes.proxy = Some(ProxyRestore { previous, operation: "network.configure-proxy-rollback" });

        let changes = &mut rollback.changes.ca;
        let applied = async {
            let mut ca_target = None;
            if let Some(path) = &request.ca_certificate_path {
                let resolver = self.resolver.as_ref();
                let target = device.ensure_certificate_authority(path, api_level, resolver, instance, changes).await?;
                ca_target = Some(target);
            }

            device.put_proxy(&proxy, instance).await?;

            let mut target_process_verified = false;
            if let Some(target) = &ca_target
                && let Some(target_directory) = changes.provisioned.as_ref().map(|ca| ca.target_directory)
            {
                let pids = device.application_pids(&request.application_id, instance).await?;
                if !pids.is_empty() {
                    if !device.ca_is_visible(target, &pids, instance).await? {
                        device.mount_in_application_namespaces(target_directory, &pids, instance, changes).await?;
                    }
                    target_process_verified = device.ca_is_visible(target, &pids, instance).await?;
                }
            }

            device.require_boot_fence(instance, "network.configure").await?;
            confirm_instance.await?;
            Ok::<_, TrailError>((ca_target, target_process_verified))
        }
        .await;

        let (ca_target, target_process_verified) = match applied {
            Ok(applied) => applied,
            Err(error) => {
                rollback.undo().await;
                return Err(error);
            }
        };

        {
            let mut ownership = self.ownership();
            ownership.active.insert(
                instance.device_id.clone(),
                ActiveNetworkState {
                    owner,
                    serial: instance.serial.clone(),
                    boot_identity: instance.boot_identity.clone(),
                    proxy: proxy.clone(),
                    traffic_id: request.traffic_id.clone(),
                    application_id: request.application_id.clone(),
                    ca_target,
                },
            );
            ownership.released.remove(&instance.device_id);
        }
        rollback.commit();
        Ok(NetworkProxyConfigurationPayload {
            proxy,
            mechanism: mechanism.to_owned(),
            ca_installed: request.ca_certificate_path.is_some(),
            requires_relaunch: requires_relaunch_by_default && !target_process_verified,
        })
    }

    /// Removes the proxy. The certificate store mounted for this boot stays: it is inert without
    /// the proxy, and unrelated processes may be reading it.
    pub async fn clear(
        &self,
        instance: &AndroidRunningInstance,
        owner: AndroidNetworkOwnerIdentity,
        confirm_instance: impl Future<Output = TrailResult<()>> + Send,
    ) -> TrailResult<()> {
        let transaction = self.begin_transaction(&instance.device_id).await;
        let (active, released_by_owner) = {
            let ownership = self.ownership();
            (
                ownership.active.get(&instance.device_id).cloned(),
                ownership.released.get(&instance.device_id) == Some(&owner),
            )
        };
        let Some(active) = active else {
            if released_by_owner {
                return confirm_instance.await;
            }
            // No capture is recorded for this device (the daemon restarted, or another generation
            // released it). The proxy setting a capture wrote lives in the guest's user data and
            // outlives both, so the app keeps sending everything to a port nobody serves. An
            // explicit clear removes it.
            return self.clear_leaked_proxy(instance, owner, confirm_instance).await;
        };
        if active.boot_identity != instance.boot_identity || active.serial != instance.serial {
            // The recorded capture belongs to an emulator boot that is gone, so its owner can never
            // match again; the proxy it wrote is still set in the guest.
            self.ownership().active.remove(&instance.device_id);
            return self.clear_leaked_proxy(instance, owner, confirm_instance).await;
        }
        require_owner(&owner, &active, &instance.device_id)?;

        let device = &self.device;
        let previous = device.read_proxy(instance).await?;
        let mut rollback = Rollback::new(self.device.clone(), instance.clone(), transaction);
        rollback.changes.proxy = Some(ProxyRestore { previous, operation: "network.clear-rollback" });
        let cleared = async {
            device.clear_proxy_setting(instance).await?;
            device.require_boot_fence(instance, "network.clear").await?;
            confirm_instance.await
        }
        .await;
        if let Err(error) = cleared {
            rollback.undo().await;
            return Err(error);
        }
        {
            let mut ownership = self.ownership();
            ownership.active.remove(&instance.device_id);
            ownership.released.insert(instance.device_id.clone(), owner);
        }
        rollback.commit();
        Ok(())
    }

    /// Runs inside the caller's transaction.
    async fn clear_leaked_proxy(
        &self,
        instance: &AndroidRunningInstance,
        owner: AndroidNetworkOwnerIdentity,
        confirm_instance: impl Future<Output = TrailResult<()>> + Send,
    ) -> TrailResult<()> {
        self.device.clear_proxy_setting(instance).await?;
        self.device.require_boot_fence(instance, "network.clear").await?;
        confirm_instance.await?;
        self.ownership().released.insert(instance.device_id.clone(), owner);
        Ok(())
    }

    /// Whether the device still has what `owner` configured for this traffic and app.
    pub async fn probe(
        &self,
        instance: &AndroidRunningInstance,
        owner: AndroidNetworkOwnerIdentity,
        request: &NetworkProxyProbeRequest,
        confirm_instance: impl Future<Output = TrailResult<()>> + Send,
    ) -> TrailResult<NetworkProxyProbePayload> {
        let _transaction = self.begin_transaction(&instance.device_id).await;
        let active = self.ownership().active.get(&instance.device_id).cloned();
        let Some(active) = active else {
            return Err(missing_owner(&instance.device_id));
        };
        require_owner(&owner, &active, &instance.device_id)?;

        let payload = if active.traffic_id != request.traffic_id || active.application_id != request.application_id {
            unverified("network-traffic-mismatch")
        } else if active.serial != instance.serial {
            unverified("device-instance-changed")
        } else if active.boot_identity != instance.boot_identity {
            unverified("device-boot-changed")
        } else {
            match self.probe_native_state(&active, request, instance).await {
                Err(error) if error.code == TrailErrorCode::DeviceChanged => unverified("device-boot-changed"),
                probed => probed?,
            }
        };
        confirm_instance.await?;
        Ok(payload)
    }

    async fn probe_native_state(
        &self,
        active: &ActiveNetworkState,
        request: &NetworkProxyProbeRequest,
        instance: &AndroidRunningInstance,
    ) -> TrailResult<NetworkProxyProbePayload> {
        let device = &self.device;
        if device.read_proxy(instance).await?.as_deref() != Some(active.proxy.as_str()) {
            return Ok(unverified("android-global-proxy-mismatch"));
        }
        let pids = device.application_pids(&active.application_id, instance).await?;
        if let Some(target) = &active.ca_target {
            let visible = if pids.is_empty() {
                device.ca_is_visible_in_zygotes(target, instance).await?
            } else {
                device.ca_is_visible(target, &pids, instance).await?
            };
            if !visible {
                return Ok(unverified("android-certificate-authority-unavailable"));
            }
        }
        device.require_boot_fence(instance, "network.probe").await?;
        Ok(NetworkProxyProbePayload {
            verified: true,
            traffic_id: Some(request.traffic_id.clone()),
            process_id: pids.first().and_then(|pid| pid.parse().ok()),
            reason: None,
        })
    }

    fn ownership(&self) -> std::sync::MutexGuard<'_, Ownership> {
        self.ownership.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The device's next turn. The lock is fair, and a caller that gives up while queued leaves the
    /// queue without stranding it.
    async fn begin_transaction(&self, device_id: &DeviceId) -> OwnedMutexGuard<()> {
        #[cfg(test)]
        let (lock, _queued) = {
            use std::sync::atomic::Ordering;
            let mut gates = self.gates.lock().unwrap_or_else(PoisonError::into_inner);
            let gate = gates.entry(device_id.clone()).or_default();
            let waiting = gate.waiting.clone();
            waiting.fetch_add(1, Ordering::SeqCst);
            let queued = trail_base::OnDrop::new(move || {
                waiting.fetch_sub(1, Ordering::SeqCst);
            });
            (gate.lock.clone(), queued)
        };
        #[cfg(not(test))]
        let lock = {
            let mut gates = self.gates.lock().unwrap_or_else(PoisonError::into_inner);
            gates.entry(device_id.clone()).or_default().lock.clone()
        };
        lock.lock_owned().await
    }

    /// How many callers wait for the device's turn.
    #[cfg(test)]
    pub(super) fn transaction_queue_depth(&self, device_id: &DeviceId) -> usize {
        let gates = self.gates.lock().unwrap_or_else(PoisonError::into_inner);
        gates.get(device_id).map_or(0, |gate| gate.waiting.load(std::sync::atomic::Ordering::SeqCst))
    }

    /// Waits until every transaction asked for before this call, rollbacks included, has ended.
    #[cfg(test)]
    pub(super) async fn settled(&self, device_id: &DeviceId) {
        drop(self.begin_transaction(device_id).await);
    }

    fn validate_claim(&self, owner: &AndroidNetworkOwnerIdentity, device_id: &DeviceId) -> TrailResult<()> {
        let ownership = self.ownership();
        let Some(active) = ownership.active.get(device_id) else { return Ok(()) };
        if active.owner == *owner || owner.generation > active.owner.generation {
            return Ok(());
        }
        if owner.generation < active.owner.generation {
            return Err(stale_owner(active, device_id));
        }
        Err(owner_details(
            TrailError::new(TrailErrorCode::ClaimConflict, "Android Network is already owned by another Session."),
            active,
            device_id,
        ))
    }
}

fn unverified(reason: &str) -> NetworkProxyProbePayload {
    NetworkProxyProbePayload { verified: false, reason: Some(reason.to_owned()), ..Default::default() }
}

fn require_owner(
    owner: &AndroidNetworkOwnerIdentity,
    active: &ActiveNetworkState,
    device_id: &DeviceId,
) -> TrailResult<()> {
    if active.owner == *owner { Ok(()) } else { Err(stale_owner(active, device_id)) }
}

fn missing_owner(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::SessionStale, "Android Network has no owner in this provider generation.")
        .detail("deviceId", device_id.as_str())
        .detail("capability", "network")
}

fn stale_owner(active: &ActiveNetworkState, device_id: &DeviceId) -> TrailError {
    owner_details(
        TrailError::new(TrailErrorCode::SessionStale, "Android Network belongs to another Session generation."),
        active,
        device_id,
    )
}

fn owner_details(error: TrailError, active: &ActiveNetworkState, device_id: &DeviceId) -> TrailError {
    error
        .detail("deviceId", device_id.as_str())
        .detail("capability", "network")
        .detail("sessionId", &active.owner.session_id)
        .detail("generation", active.owner.generation.to_string())
}
