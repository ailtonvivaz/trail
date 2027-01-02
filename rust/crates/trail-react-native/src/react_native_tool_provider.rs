use crate::log::LOG;
use crate::metro_inspector_client::MetroInspectorClient;
use crate::react_native_models::{
    MetroEndpoint, MetroTarget, ReactNativeDeviceIdentity, ReactNativeInspectionState, ReactNativeStatus,
    ReactNativeStatusTarget,
};
use crate::react_native_target_matcher::ReactNativeTargetMatcher;
use crate::react_native_target_ownership::{
    ReactNativeDeviceLog, ReactNativeOwnershipOutcome, ReactNativeOwnershipProof, ReactNativeTargetOwnership,
};
use async_trait::async_trait;
use std::sync::Arc;
use trail_base::{Buffering, Capabilities, DeviceId, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_device::DeviceDescriptor;
use trail_diagnostics::{LogFollowProviderEvent, LogFollowProviderSubscription};
use trail_logging::LogValue;

/// The device session React Native inspection works through.
pub trait ReactNativeSessionAccess: Capabilities {
    fn device_id(&self) -> DeviceId;
}

/// What a device platform contributes to finding a React Native app's inspector: where Metro may
/// be reachable from that device, and how React Native names the device in Metro's list.
#[async_trait]
pub trait ReactNativeToolProvider: Send + Sync {
    fn provider_id(&self) -> String;

    /// Metro endpoints on the host where `application_id` may find its dev server, most likely
    /// first. A platform that can read the app's own dev-server setting answers that one port only.
    async fn react_native_metro_candidates(
        &self,
        access: &Arc<dyn ReactNativeSessionAccess>,
        application_id: &str,
    ) -> TrailResult<Vec<MetroEndpoint>>;

    /// How React Native reports this device. `device` is what Trail knows about it.
    async fn react_native_device_identity(
        &self,
        access: &Arc<dyn ReactNativeSessionAccess>,
        device: &DeviceDescriptor,
    ) -> TrailResult<ReactNativeDeviceIdentity>;
}

/// The app's own platform log on the device (`system` source: the JavaScript console is the very
/// channel an ownership marker must not go through), **with** the ownership markers every other
/// log reader leaves out.
#[async_trait]
pub trait ReactNativeOwnershipLogs: Send + Sync {
    async fn follow_ownership_log(
        &self,
        application_id: &str,
        access: &Arc<dyn ReactNativeSessionAccess>,
    ) -> TrailResult<LogFollowProviderSubscription>;
}

/// The error of a device platform without React Native inspection.
pub fn react_native_provider_missing(provider_id: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The Tool provider does not implement React Native inspection.",
    )
    .detail("providerId", provider_id)
}

pub struct ReactNativeDefaults;

impl ReactNativeDefaults {
    /// Metro's default port for both the React Native and the Expo CLIs.
    pub fn metro() -> MetroEndpoint {
        MetroEndpoint::new(8081)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReactNativeLocated {
    pub status: ReactNativeStatus,
    /// The target to attach to, only when `status.state` is `Connected`.
    pub target: Option<MetroTarget>,
}

impl ReactNativeLocated {
    pub(crate) fn without_target(state: ReactNativeInspectionState, metro: Option<MetroEndpoint>) -> Self {
        Self { status: ReactNativeStatus { state, metro, target: None }, target: None }
    }

    pub(crate) fn connected(target: &MetroTarget, endpoint: &MetroEndpoint) -> Self {
        let summary = ReactNativeStatusTarget {
            id: target.id.clone(),
            device_name: target.device_name.clone(),
            capabilities: target.capabilities,
            react_native_version: None,
        };
        // A React Native that allows one debugger is read too: Trail shares one session per
        // app and steps aside when another debugger takes it.
        Self {
            status: ReactNativeStatus {
                state: ReactNativeInspectionState::Connected,
                metro: Some(endpoint.clone()),
                target: Some(summary),
            },
            target: Some(target.clone()),
        }
    }
}

/// Looks for one app's React Native target across the device's Metro candidates.
///
/// One locator per daemon keeps what it proved about which device runs each app instance.
#[derive(Clone)]
pub struct ReactNativeInspectorLocator {
    pub(crate) client: MetroInspectorClient,
    ownership: Arc<ReactNativeTargetOwnership>,
}

impl Default for ReactNativeInspectorLocator {
    fn default() -> Self {
        Self::new(MetroInspectorClient::default(), Arc::new(ReactNativeTargetOwnership::default()))
    }
}

impl ReactNativeInspectorLocator {
    pub fn new(client: MetroInspectorClient, ownership: Arc<ReactNativeTargetOwnership>) -> Self {
        Self { client, ownership }
    }

    /// `proof` is required when `identity.requires_ownership_proof`; without it such a device's
    /// targets stay `AmbiguousTarget`.
    pub async fn locate(
        &self,
        application_id: &str,
        identity: &ReactNativeDeviceIdentity,
        candidates: &[MetroEndpoint],
        proof: Option<&ReactNativeOwnershipProof>,
    ) -> ReactNativeLocated {
        let mut answered: Option<&MetroEndpoint> = None;
        let mut unproven: Option<&MetroEndpoint> = None;
        let mut unique: Vec<&MetroEndpoint> = Vec::new();
        for candidate in candidates {
            if !unique.contains(&candidate) {
                unique.push(candidate);
            }
        }
        for endpoint in unique {
            let Some(targets) = self.client.targets(endpoint).await else { continue };
            answered.get_or_insert(endpoint);
            let matching = ReactNativeTargetMatcher::candidates(&targets, application_id, identity);
            let Some(first) = matching.first() else { continue };
            let lone = matching.len() == 1;
            if !identity.requires_ownership_proof {
                if lone {
                    return ReactNativeLocated::connected(first, endpoint);
                }
                return ReactNativeLocated::without_target(
                    ReactNativeInspectionState::AmbiguousTarget,
                    Some(endpoint.clone()),
                );
            }
            // A lone target that allows one debugger cannot be challenged (opening a session would
            // take it from React Native DevTools). On the only physical device of its platform it
            // is taken without a challenge; any target that can prove itself must.
            if lone && !identity.has_physical_peers && !first.capabilities.supports_multiple_debuggers {
                return ReactNativeLocated::connected(first, endpoint);
            }
            let Some(proof) = proof else {
                unproven.get_or_insert(endpoint);
                continue;
            };
            match self.ownership.owner(&matching, proof, &endpoint.origin()).await {
                ReactNativeOwnershipOutcome::Owned(target) => {
                    return ReactNativeLocated::connected(&target, endpoint);
                }
                ReactNativeOwnershipOutcome::NotHere => {}
                ReactNativeOwnershipOutcome::Unproven => {
                    unproven.get_or_insert(endpoint);
                }
            }
        }
        if let Some(unproven) = unproven {
            return ReactNativeLocated::without_target(
                ReactNativeInspectionState::AmbiguousTarget,
                Some(unproven.clone()),
            );
        }
        let state = if answered.is_none() {
            ReactNativeInspectionState::NoMetro
        } else {
            ReactNativeInspectionState::TargetNotFound
        };
        ReactNativeLocated::without_target(state, answered.cloned())
    }
}

/// Finds the selected app's React Native inspector on this device over HTTP. A physical device's
/// candidates prove which one runs here through a short debugger session each (only on targets
/// that allow several debuggers) and this device's log, once per app instance.
/// `other_devices` are the other devices Trail knows on the same platform: a target reporting one
/// of their names belongs to that device, never to this one.
pub async fn locate_react_native(
    application_id: &str,
    device: &DeviceDescriptor,
    other_devices: &[DeviceDescriptor],
    access: &Arc<dyn ReactNativeSessionAccess>,
    provider: &Arc<dyn ReactNativeToolProvider>,
    logs: &Arc<dyn ReactNativeOwnershipLogs>,
    locator: &ReactNativeInspectorLocator,
) -> TrailResult<ReactNativeLocated> {
    let identity = provider.react_native_device_identity(access, device).await?.excluding(other_devices);
    let candidates = provider.react_native_metro_candidates(access, application_id).await?;
    let proof = identity
        .requires_ownership_proof
        .then(|| ownership_proof(application_id.to_owned(), access.clone(), logs.clone()));
    Ok(locator.locate(application_id, &identity, &candidates, proof.as_ref()).await)
}

fn ownership_proof(
    application_id: String,
    access: Arc<dyn ReactNativeSessionAccess>,
    logs: Arc<dyn ReactNativeOwnershipLogs>,
) -> ReactNativeOwnershipProof {
    ReactNativeOwnershipProof::new(access.device_id(), move || {
        let (application_id, access, logs) = (application_id.clone(), access.clone(), logs.clone());
        async move { Ok(device_log(logs.follow_ownership_log(&application_id, &access).await?)) }
    })
}

/// The messages of a followed log.
fn device_log(mut subscription: LogFollowProviderSubscription) -> ReactNativeDeviceLog {
    let (sender, messages) = event_stream(Buffering::Unbounded);
    let mut events = std::mem::replace(&mut subscription.events, event_stream(Buffering::Unbounded).1);
    let output = sender.clone();
    let pump = OwnedTask::spawn(async move {
        while let Some(event) = events.next().await {
            match event {
                Ok(LogFollowProviderEvent::Entry(entry)) => {
                    output.send(Ok(entry.message));
                }
                Ok(_) => {}
                Err(error) => {
                    LOG.debug("Ownership log failed", &[("cause", LogValue::error(&error))]);
                    output.send(Err(error));
                    break;
                }
            }
        }
        output.finish();
    });
    let cancel = pump.abort_handle();
    sender.on_termination(move |_| cancel.abort());
    let subscription = Arc::new(subscription);
    let pump = Arc::new(pump);
    ReactNativeDeviceLog::new(messages, move || {
        let (subscription, pump) = (subscription.clone(), pump.clone());
        async move {
            pump.abort_handle().abort();
            subscription.close().await;
        }
    })
}
