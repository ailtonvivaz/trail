//! The physical devices Trail remembers, and their union with what discovery sees.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Mutex;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceEnvironment, DeviceId, DevicePlatform, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoverySnapshot, DeviceObservedState,
    DevicePresence, DeviceTransport, PhysicalDeviceConnection, PhysicalDeviceDiagnostic,
    SafeDiagnostic,
};

static LOG: Logger = Logger::new(Area::Runtime, "known-devices");

/// A physical device Trail remembers across runs: what the user sees in the list while the device
/// is unplugged. The platform keeps virtual devices, so only physical ones are recorded.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KnownDevice {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    pub platform: DevicePlatform,
    pub name: String,
    pub runtime: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hardware_model: Option<String>,
    /// The commercial model name (`DeviceDescriptor.model_name`) at the last sighting.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_name: Option<String>,
    /// The maker (`DeviceDescriptor.manufacturer`) at the last sighting; `None` in a file written
    /// before it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub manufacturer: Option<String>,
    pub first_seen_milliseconds: i64,
    pub last_seen_milliseconds: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_transport: Option<DeviceTransport>,
    /// Whether a Wi-Fi route was listed at the last sighting (`None` in a file written before it).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_had_wireless_route: Option<bool>,
}

impl KnownDevice {
    pub fn new(
        device_id: DeviceId,
        platform: DevicePlatform,
        name: impl Into<String>,
        runtime: impl Into<String>,
        first_seen_milliseconds: i64,
        last_seen_milliseconds: i64,
    ) -> Self {
        Self {
            device_id,
            platform,
            name: name.into(),
            runtime: runtime.into(),
            hardware_model: None,
            model_name: None,
            manufacturer: None,
            first_seen_milliseconds,
            last_seen_milliseconds,
            last_transport: None,
            last_had_wireless_route: None,
        }
    }

    fn with_last_seen(&self, milliseconds: i64) -> Self {
        Self {
            last_seen_milliseconds: milliseconds,
            ..self.clone()
        }
    }

    fn descriptor_init(
        &self,
        observed_state: DeviceObservedState,
        observed_monotonic: u64,
    ) -> DeviceDescriptorInit {
        DeviceDescriptorInit {
            platform: self.platform,
            environment: DeviceEnvironment::Physical,
            hardware_model: self.hardware_model.clone(),
            model_name: self.model_name.clone(),
            manufacturer: self.manufacturer.clone(),
            is_known: true,
            last_seen_milliseconds: Some(self.last_seen_milliseconds),
            ..DeviceDescriptorInit::new(
                self.device_id.clone(),
                &self.name,
                &self.runtime,
                observed_state,
                observed_monotonic,
            )
        }
    }

    /// The listing of the device while it is not reachable.
    /// `explanation` says why it is gone (a `device_disconnected` diagnostic with a sentence and
    /// fields); `None` gives the plain one.
    fn disconnected_descriptor(
        &self,
        observed_monotonic: u64,
        explanation: Option<SafeDiagnostic>,
    ) -> TrailResult<DeviceDescriptor> {
        DeviceDescriptor::new(DeviceDescriptorInit {
            diagnostic: Some(
                explanation
                    .unwrap_or_else(|| PhysicalDeviceDiagnostic::DeviceDisconnected.diagnostic()),
            ),
            presence: Some(DevicePresence::Disconnected),
            last_transport: self.last_transport,
            last_had_wireless_route: self.last_had_wireless_route.unwrap_or(false),
            ..self.descriptor_init(DeviceObservedState::Unavailable, observed_monotonic)
        })
    }

    /// The listing of a remembered device passively heard on Wi-Fi while another Trail holds its
    /// exclusive heartbeat: keeps the remembered metadata and marks it connected on the network so
    /// the catalog shows `inUseByOtherTrail` without opening a competing heartbeat.
    fn deferred_network_descriptor(
        &self,
        observed_monotonic: u64,
    ) -> TrailResult<DeviceDescriptor> {
        let connection = PhysicalDeviceConnection::new(
            [DeviceTransport::Network],
            DeviceTransport::Network,
            self.hardware_model
                .clone()
                .unwrap_or_else(|| "unknown".to_owned()),
            Some(true),
            None,
        )?;
        DeviceDescriptor::new(DeviceDescriptorInit {
            physical_connection: Some(connection),
            presence: Some(DevicePresence::Connected),
            last_transport: Some(DeviceTransport::Network),
            last_had_wireless_route: true,
            ..self.descriptor_init(DeviceObservedState::Started, observed_monotonic)
        })
    }
}

/// Where the known physical devices live between runs. The daemon owns the file; this states the
/// contract.
#[async_trait]
pub trait KnownDeviceStore: Send + Sync {
    /// What is stored; an unreadable store is empty (the implementation reports why).
    async fn load(&self) -> Vec<KnownDevice>;
    async fn save(&self, devices: Vec<KnownDevice>) -> TrailResult<()>;
}

/// A store that keeps nothing past the process. Tests and tools without a data directory.
#[derive(Debug, Default)]
pub struct InMemoryKnownDeviceStore {
    devices: Mutex<Vec<KnownDevice>>,
}

impl InMemoryKnownDeviceStore {
    pub fn new(devices: Vec<KnownDevice>) -> Self {
        Self {
            devices: Mutex::new(devices),
        }
    }
}

#[async_trait]
impl KnownDeviceStore for InMemoryKnownDeviceStore {
    async fn load(&self) -> Vec<KnownDevice> {
        crate::locked(&self.devices).clone()
    }

    async fn save(&self, devices: Vec<KnownDevice>) -> TrailResult<()> {
        *crate::locked(&self.devices) = devices;
        Ok(())
    }
}

/// How stale a stored `last_seen` of a present device may get before the file is rewritten just to
/// advance it.
pub const DEFAULT_LAST_SEEN_WRITE_THROTTLE_MILLISECONDS: i64 = 10 * 60 * 1000;

/// What [`KnownDeviceMerge::merge`] reads.
#[derive(Debug, Clone)]
pub struct KnownDeviceMergeInput {
    /// What discovery found now.
    pub present: DeviceDiscoverySnapshot,
    /// The stored records.
    pub known: Vec<KnownDevice>,
    /// The physical devices the previous merge found connected; one that is gone now has its
    /// `last_seen` recorded.
    pub previously_present: HashSet<DeviceId>,
    pub now_milliseconds: i64,
    /// A present device's `last_seen` is always `now` in the result, but the file counts as changed
    /// for that alone only once the stored value is older than this.
    pub last_seen_write_throttle_milliseconds: i64,
    pub disconnection_explanations: HashMap<DeviceId, SafeDiagnostic>,
    pub deferred_network_devices: HashSet<DeviceId>,
}

impl KnownDeviceMergeInput {
    pub fn new(
        present: DeviceDiscoverySnapshot,
        known: Vec<KnownDevice>,
        now_milliseconds: i64,
    ) -> Self {
        Self {
            present,
            known,
            previously_present: HashSet::new(),
            now_milliseconds,
            last_seen_write_throttle_milliseconds: DEFAULT_LAST_SEEN_WRITE_THROTTLE_MILLISECONDS,
            disconnection_explanations: HashMap::new(),
            deferred_network_devices: HashSet::new(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct KnownDeviceMergeResult {
    pub snapshot: DeviceDiscoverySnapshot,
    pub known: Vec<KnownDevice>,
    /// True only when the stored file must be written again.
    pub changed: bool,
}

/// The union of what discovery sees now and what Trail remembers, as a pure function.
pub struct KnownDeviceMerge;

impl KnownDeviceMerge {
    pub fn merge(input: KnownDeviceMergeInput) -> KnownDeviceMergeResult {
        let now = input.now_milliseconds;
        let stored_count = input.known.len();
        let mut records: BTreeMap<DeviceId, KnownDevice> = input
            .known
            .into_iter()
            .map(|record| (record.device_id.clone(), record))
            .collect();
        let mut changed = records.len() != stored_count;
        let mut devices = Vec::new();
        let mut present_physical = HashSet::new();
        let present = input.present;

        for device in present.devices {
            if device.environment != DeviceEnvironment::Physical {
                devices.push(device);
                continue;
            }
            present_physical.insert(device.device_id.clone());
            let existing = records.get(&device.device_id).cloned();
            let existing = existing.as_ref();
            let connection = device.physical_connection.as_ref();
            let transport = connection
                .map(|c| c.active_transport)
                .or_else(|| existing?.last_transport);
            let had_wireless = connection
                .map(|c| c.transports.contains(&DeviceTransport::Network))
                .or_else(|| existing?.last_had_wireless_route);
            let hardware_model = device
                .hardware_model
                .clone()
                .or_else(|| connection.map(|c| c.hardware_model.clone()))
                .or_else(|| existing?.hardware_model.clone());
            let model_name = device
                .model_name
                .clone()
                .or_else(|| existing?.model_name.clone());
            let manufacturer = device
                .manufacturer
                .clone()
                .or_else(|| existing?.manufacturer.clone());
            // A device that does not trust this host (or cannot be read) is listed by its raw
            // identifier: the last name it gave stays, in the list and in the record, instead of the
            // UDID.
            let name = if device.name == device.device_id.native_identifier() {
                existing.map_or_else(|| device.name.clone(), |e| e.name.clone())
            } else {
                device.name.clone()
            };
            let record = KnownDevice {
                device_id: device.device_id.clone(),
                platform: device.platform,
                name: name.clone(),
                runtime: device.runtime.clone(),
                hardware_model,
                model_name: model_name.clone(),
                manufacturer: manufacturer.clone(),
                first_seen_milliseconds: existing.map_or(now, |e| e.first_seen_milliseconds),
                last_seen_milliseconds: now,
                last_transport: transport,
                last_had_wireless_route: had_wireless,
            };
            match existing {
                Some(existing) => {
                    let metadata_unchanged = existing.with_last_seen(now) == record;
                    let stale = now.saturating_sub(existing.last_seen_milliseconds)
                        >= input.last_seen_write_throttle_milliseconds;
                    if !metadata_unchanged || stale {
                        changed = true;
                    }
                }
                None => changed = true,
            }
            records.insert(device.device_id.clone(), record);
            let rebuilt = DeviceDescriptor::new(DeviceDescriptorInit {
                environment: DeviceEnvironment::Physical,
                name,
                model_name,
                manufacturer,
                presence: Some(DevicePresence::Connected),
                is_known: true,
                last_seen_milliseconds: None,
                last_transport: transport,
                last_had_wireless_route: had_wireless.unwrap_or(false),
                ..device.to_init()
            });
            match rebuilt {
                Ok(descriptor) => devices.push(descriptor),
                Err(error) => {
                    // Built from a descriptor that already validated; keep the device as discovered.
                    LOG.debug(
                        "known_merge_present_rebuild_failed",
                        &[
                            ("device", LogValue::private(&device.device_id)),
                            ("error", LogValue::private(error.code)),
                        ],
                    );
                    devices.push(device);
                }
            }
        }

        let gone: Vec<DeviceId> = records
            .keys()
            .filter(|id| !present_physical.contains(*id))
            .cloned()
            .collect();
        for device_id in gone {
            let Some(mut record) = records.get(&device_id).cloned() else {
                continue;
            };
            if input.deferred_network_devices.contains(&device_id) {
                match record.deferred_network_descriptor(0) {
                    Ok(descriptor) => devices.push(descriptor),
                    Err(error) => LOG.debug(
                        "known_merge_deferred_rejected",
                        &[
                            ("device", LogValue::private(&device_id)),
                            ("error", LogValue::private(error.code)),
                        ],
                    ),
                }
                continue;
            }
            if input.previously_present.contains(&device_id) {
                // The last moment the device was seen is when it left.
                record = record.with_last_seen(now);
                records.insert(device_id.clone(), record.clone());
                changed = true;
            }
            match record.disconnected_descriptor(
                0,
                input.disconnection_explanations.get(&device_id).cloned(),
            ) {
                Ok(descriptor) => devices.push(descriptor),
                // A record the descriptor rejects (empty name, namespace mismatch) stays in the file
                // but is not listed.
                Err(error) => LOG.debug(
                    "known_merge_record_rejected",
                    &[
                        ("device", LogValue::private(&device_id)),
                        ("error", LogValue::private(error.code)),
                    ],
                ),
            }
        }

        devices.sort_by(DeviceDescriptor::deterministic_cmp);
        KnownDeviceMergeResult {
            snapshot: DeviceDiscoverySnapshot {
                devices,
                diagnostics: present.diagnostics,
                not_configured: present.not_configured,
                configuration_required: present.configuration_required,
            },
            known: records.into_values().collect(),
            changed,
        }
    }
}
