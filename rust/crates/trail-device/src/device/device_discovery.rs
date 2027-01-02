//! Listing the devices of every platform provider as one inventory.

use std::collections::{BTreeMap, HashSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use async_trait::async_trait;
use tokio::task::JoinSet;
use trail_base::{Capabilities, DeviceId, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::{
    DeviceDescriptor, DeviceDiscoverySnapshot, DiagnosticField, HostPlatformConfiguration, HostPlatformSetup,
    SafeDiagnostic,
};

static LOG: Logger = Logger::new(Area::Runtime, "device-discovery");

/// Its optional abilities ([`PhysicalDeviceDisconnectionExplaining`],
/// [`PhysicalDeviceDeferredPresenceReporting`]) are asked with `capability_of`.
#[async_trait]
pub trait DeviceDiscoveryProvider: Capabilities {
    fn adapter_id(&self) -> String;

    /// Evidence-based toolchain presence.
    async fn host_platform_configuration(&self) -> HostPlatformConfiguration {
        HostPlatformConfiguration::Configured
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>>;
}

/// A discovery provider that can say why a physical device it remembers is not reachable now (an
/// iPhone's Wi-Fi loss, a denied permission). The answer is the descriptor's own
/// `device_disconnected` diagnostic with a sentence and fields, so every client (CLI, MCP, Desktop)
/// reads the same thing; `None` when it has nothing to add.
pub trait PhysicalDeviceDisconnectionExplaining: DeviceDiscoveryProvider {
    fn disconnection_explanation(&self, device_id: &DeviceId) -> Option<SafeDiagnostic>;
}

/// A discovery provider that sees physical devices passively on the network whose active probe (e.g.
/// an exclusive lockdown heartbeat) was deferred because another Trail on this host holds them.
pub trait PhysicalDeviceDeferredPresenceReporting: DeviceDiscoveryProvider {
    fn deferred_network_device_ids(&self) -> HashSet<DeviceId>;
}

struct ProviderOutcome {
    adapter_id: String,
    devices: Vec<DeviceDescriptor>,
    diagnostic: Option<SafeDiagnostic>,
    not_configured: Option<HostPlatformSetup>,
}

impl ProviderOutcome {
    fn failed(adapter_id: String, cause: &str) -> Self {
        let diagnostic = SafeDiagnostic::new(
            "adapter_discovery_failed",
            "A device adapter could not complete discovery.",
            vec![DiagnosticField::new("adapterId", &adapter_id), DiagnosticField::new("cause", cause)],
        );
        Self { adapter_id, devices: Vec::new(), diagnostic: Some(diagnostic), not_configured: None }
    }
}

#[derive(Clone)]
pub struct DeviceDiscovery {
    providers: Vec<Arc<dyn DeviceDiscoveryProvider>>,
    /// Set by the first discovery, whose cost per platform goes to the log: a cold host toolchain
    /// makes it many times slower than the ones after it.
    discovered: Arc<AtomicBool>,
}

impl DeviceDiscovery {
    pub fn new(providers: Vec<Arc<dyn DeviceDiscoveryProvider>>) -> Self {
        Self { providers, discovered: Arc::default() }
    }

    pub async fn discover(&self) -> DeviceDiscoverySnapshot {
        let first = !self.discovered.swap(true, Ordering::Relaxed);
        let mut group = JoinSet::new();
        let mut names = std::collections::HashMap::new();
        for provider in &self.providers {
            let provider = provider.clone();
            let adapter_id = provider.adapter_id();
            let name = adapter_id.clone();
            let handle = group.spawn(async move {
                let started = Instant::now();
                let configuration = provider.host_platform_configuration().await;
                let configured = started.elapsed();
                if let HostPlatformConfiguration::NotConfigured(setup) = configuration {
                    return ProviderOutcome {
                        adapter_id,
                        devices: Vec::new(),
                        diagnostic: None,
                        not_configured: Some(setup),
                    };
                }
                let listed = provider.discover_devices().await;
                if first {
                    LOG.debug(
                        "First discovery",
                        &[
                            ("adapter", LogValue::id(&adapter_id)),
                            ("configurationMilliseconds", LogValue::public(configured.as_millis())),
                            ("milliseconds", LogValue::public(started.elapsed().as_millis())),
                        ],
                    );
                }
                match listed {
                    Ok(devices) => ProviderOutcome { adapter_id, devices, diagnostic: None, not_configured: None },
                    Err(error) => ProviderOutcome::failed(adapter_id, error.code.as_str()),
                }
            });
            names.insert(handle.id(), name);
        }

        let mut outcomes = Vec::new();
        while let Some(joined) = group.join_next_with_id().await {
            match joined {
                Ok((_, outcome)) => outcomes.push(outcome),
                Err(error) => {
                    // A provider that panicked is reported like any other failure.
                    LOG.error("device_discovery_task_failed", &[("error", LogValue::error(&error))]);
                    if let Some(name) = names.get(&error.id()) {
                        outcomes.push(ProviderOutcome::failed(name.clone(), TrailErrorCode::Internal.as_str()));
                    }
                }
            }
        }
        outcomes.sort_by(|a, b| a.adapter_id.cmp(&b.adapter_id));
        Self::merge(outcomes)
    }

    fn merge(outcomes: Vec<ProviderOutcome>) -> DeviceDiscoverySnapshot {
        let configuration_required =
            !outcomes.is_empty() && outcomes.iter().all(|outcome| outcome.not_configured.is_some());
        let mut devices_by_id: BTreeMap<DeviceId, DeviceDescriptor> = BTreeMap::new();
        let mut conflicted = HashSet::new();
        let mut diagnostics: Vec<SafeDiagnostic> =
            outcomes.iter().filter_map(|outcome| outcome.diagnostic.clone()).collect();
        let mut not_configured = Vec::new();

        for outcome in outcomes {
            not_configured.extend(outcome.not_configured);
            let mut candidates = outcome.devices;
            candidates.sort_by(DeviceDescriptor::deterministic_cmp);
            for candidate in candidates {
                if conflicted.contains(&candidate.device_id) {
                    continue;
                }
                let Some(existing) = devices_by_id.get(&candidate.device_id) else {
                    devices_by_id.insert(candidate.device_id.clone(), candidate);
                    continue;
                };
                if existing.has_same_observation(&candidate) {
                    if candidate.observed_monotonic_nanoseconds > existing.observed_monotonic_nanoseconds {
                        devices_by_id.insert(candidate.device_id.clone(), candidate);
                    }
                } else {
                    let id = candidate.device_id;
                    devices_by_id.remove(&id);
                    diagnostics.push(SafeDiagnostic::new(
                        TrailErrorCode::DeviceIdentityConflict.as_str(),
                        "Adapters reported incompatible data for one device ID.",
                        vec![DiagnosticField::new("deviceId", id.as_str())],
                    ));
                    conflicted.insert(id);
                }
            }
        }

        let mut devices: Vec<DeviceDescriptor> = devices_by_id.into_values().collect();
        devices.sort_by(DeviceDescriptor::deterministic_cmp);
        diagnostics.sort_by_cached_key(diagnostic_key);
        DeviceDiscoverySnapshot { devices, diagnostics, not_configured, configuration_required }
    }
}

fn diagnostic_key(diagnostic: &SafeDiagnostic) -> (String, String, String) {
    let fields: Vec<String> = diagnostic.fields.iter().map(|field| format!("{}={}", field.key, field.value)).collect();
    (diagnostic.code.clone(), diagnostic.message.clone(), fields.join("\u{0}"))
}
