//! Where Trail remembers how it should run Simulators.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::SystemTime;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use tokio::sync::Mutex;
use trail_base::TrailResult;
use trail_device::{
    SimulatorFeatureEnablement, SimulatorFeatureId, SimulatorFeatureNotice, SimulatorProfileConfig,
    SimulatorProfileConfiguring, SimulatorProfileSettings,
};
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};
use crate::state_errors::could_not_save;

static LOG: Logger = Logger::new(Area::Daemon, "simulator-profile");

const CURRENT_SCHEMA_VERSION: u16 = 1;

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Document {
    schema_version: u16,
    config: SimulatorProfileConfig,
}

/// Where Trail remembers how it should run Simulators: one document, read and written the same way
/// by the CLI, the MCP and the Desktop.
///
/// The store owns the whole read-modify-write, and each change is written atomically before the
/// in-memory copy advances, so two surfaces changing a profile at once cannot lose one another's
/// edit. A document Trail cannot read is reported and replaced by the defaults rather than failing
/// a boot: the worst case of this feature is a stock Simulator, never a broken one.
pub struct DaemonSimulatorProfileStore {
    file: PathBuf,
    now: Arc<dyn Fn() -> SystemTime + Send + Sync>,
    seed: SimulatorProfileConfig,
    cached: Mutex<Option<SimulatorProfileConfig>>,
}

impl DaemonSimulatorProfileStore {
    pub fn new(data_directory: &Path) -> Self {
        Self::with(data_directory, SimulatorProfileConfig::default(), Arc::new(SystemTime::now))
    }

    pub fn with(
        data_directory: &Path,
        seed: SimulatorProfileConfig,
        now: Arc<dyn Fn() -> SystemTime + Send + Sync>,
    ) -> Self {
        Self {
            file: data_directory.join("simulator-profile.json"),
            now,
            seed,
            cached: Mutex::new(None),
        }
    }

    pub fn file(&self) -> &Path {
        &self.file
    }

    fn current(&self, cached: &mut Option<SimulatorProfileConfig>) -> SimulatorProfileConfig {
        cached
            .get_or_insert_with(|| self.load().unwrap_or_else(|| self.seed.clone()))
            .clone()
    }

    fn now(&self) -> OffsetDateTime {
        OffsetDateTime::from((self.now)())
    }

    fn load(&self) -> Option<SimulatorProfileConfig> {
        if !self.file.exists() {
            return None;
        }
        let loaded = std::fs::read(&self.file)
            .map_err(|error| LogValue::error(&error))
            .and_then(|data| {
                serde_json::from_slice::<Document>(&data).map_err(|error| LogValue::error(&error))
            });
        match loaded {
            Ok(document) => Some(document.config),
            Err(reason) => {
                LOG.warning(
                    "Simulator profile config could not be read; using the defaults",
                    &[("path", LogValue::private(self.file.display())), ("reason", reason)],
                );
                None
            }
        }
    }

    fn persist(
        &self,
        cached: &mut Option<SimulatorProfileConfig>,
        config: &SimulatorProfileConfig,
    ) -> TrailResult<()> {
        let failed = |cause: &dyn std::fmt::Display| {
            could_not_save("Simulator profile configuration", &self.file, cause)
        };
        let document = Document {
            schema_version: CURRENT_SCHEMA_VERSION,
            config: config.clone(),
        };
        let data = foundation_json::encode(&document, Layout::Pretty, Slashes::Escaped)
            .map_err(|e| failed(&e))?;
        crate::atomic_file::write_creating_folder(&self.file, &data).map_err(|e| failed(&e))?;
        *cached = Some(config.clone());
        Ok(())
    }
}

#[async_trait]
impl SimulatorProfileConfiguring for DaemonSimulatorProfileStore {
    async fn configuration(&self) -> SimulatorProfileConfig {
        self.current(&mut *self.cached.lock().await)
    }

    async fn settings(&self, udid: &str) -> SimulatorProfileSettings {
        self.configuration().await.settings(udid)
    }

    async fn notices(&self, udid: &str) -> Vec<SimulatorFeatureNotice> {
        self.configuration()
            .await
            .devices
            .get(udid)
            .map(|device| device.notices.clone())
            .unwrap_or_default()
    }

    async fn set_feature(
        &self,
        feature: SimulatorFeatureId,
        enabled: bool,
        reason: &str,
        udid: &str,
    ) -> TrailResult<SimulatorProfileSettings> {
        let mut cached = self.cached.lock().await;
        let mut config = self.current(&mut cached);
        let mut device = config.devices.get(udid).cloned().unwrap_or_default();

        if enabled {
            device.enabled_features.insert(feature.clone());
            device.disabled_features.remove(&feature);
            device.enablement_reasons.retain(|entry| entry.feature != feature);
            let mut enablement = SimulatorFeatureEnablement::new(feature.clone(), reason);
            enablement.decided_at = self.now();
            device.enablement_reasons.push(enablement);
            // The question has been answered; the offer goes away.
            device.notices.retain(|notice| notice.feature != feature);
        } else {
            device.enabled_features.remove(&feature);
            device.disabled_features.insert(feature.clone());
            device.enablement_reasons.retain(|entry| entry.feature != feature);
        }

        config.devices.insert(udid.to_owned(), device);
        self.persist(&mut cached, &config)?;
        Ok(config.settings(udid))
    }

    async fn set_slim(
        &self,
        enabled: bool,
        udid: Option<&str>,
    ) -> TrailResult<SimulatorProfileConfig> {
        let mut cached = self.cached.lock().await;
        let mut config = self.current(&mut cached);
        match udid {
            Some(udid) => {
                let mut device = config.devices.get(udid).cloned().unwrap_or_default();
                device.is_slim_enabled = Some(enabled);
                config.devices.insert(udid.to_owned(), device);
            }
            None => config.is_slim_enabled = enabled,
        }
        self.persist(&mut cached, &config)?;
        Ok(config)
    }

    async fn set_device_features(
        &self,
        slim: bool,
        enabled: BTreeSet<SimulatorFeatureId>,
        reason: &str,
        udid: &str,
    ) -> TrailResult<SimulatorProfileSettings> {
        let mut cached = self.cached.lock().await;
        let mut config = self.current(&mut cached);
        let mut device = config.devices.get(udid).cloned().unwrap_or_default();
        device.is_slim_enabled = Some(slim);
        // Whatever the global choice turns on, this device's answer is the whole answer.
        device.disabled_features = config.enabled_features.difference(&enabled).cloned().collect();
        let decided_at = self.now();
        device.enablement_reasons = enabled
            .iter()
            .map(|feature| {
                let mut enablement = SimulatorFeatureEnablement::new(feature.clone(), reason);
                enablement.decided_at = decided_at;
                enablement
            })
            .collect();
        device.notices.retain(|notice| !enabled.contains(&notice.feature));
        device.enabled_features = enabled;
        config.devices.insert(udid.to_owned(), device);
        self.persist(&mut cached, &config)?;
        Ok(config.settings(udid))
    }

    async fn reset_device(&self, udid: &str) -> TrailResult<SimulatorProfileSettings> {
        let mut cached = self.cached.lock().await;
        let mut config = self.current(&mut cached);
        config.devices.remove(udid);
        self.persist(&mut cached, &config)?;
        Ok(config.settings(udid))
    }

    async fn raise_notice(&self, notice: SimulatorFeatureNotice, udid: &str) -> TrailResult<()> {
        let mut cached = self.cached.lock().await;
        let mut config = self.current(&mut cached);
        let mut device = config.devices.get(udid).cloned().unwrap_or_default();
        // A feature already on needs no offer, and the same offer twice is noise.
        if device.enabled_features.contains(&notice.feature)
            || device.notices.iter().any(|raised| raised.feature == notice.feature)
        {
            return Ok(());
        }
        device.notices.push(notice);
        config.devices.insert(udid.to_owned(), device);
        self.persist(&mut cached, &config)
    }

    async fn clear_notice(&self, feature: &SimulatorFeatureId, udid: &str) -> TrailResult<()> {
        let mut cached = self.cached.lock().await;
        let mut config = self.current(&mut cached);
        let Some(mut device) = config.devices.get(udid).cloned() else {
            return Ok(());
        };
        if !device.notices.iter().any(|notice| notice.feature == *feature) {
            return Ok(());
        }
        device.notices.retain(|notice| notice.feature != *feature);
        if device.is_empty() {
            config.devices.remove(udid);
        } else {
            config.devices.insert(udid.to_owned(), device);
        }
        self.persist(&mut cached, &config)
    }
}
