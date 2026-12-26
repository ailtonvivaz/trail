//! Fakes and fixtures the tests share.

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_device::{
    SimulatorFeatureEnablement, SimulatorFeatureId, SimulatorFeatureNotice, SimulatorProfileConfig,
    SimulatorProfileConfiguring, SimulatorProfileDeviceConfig, SimulatorProfileSettings,
};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand,
};

pub(super) fn strings(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

pub(super) fn set(values: &[&str]) -> BTreeSet<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

pub(super) fn feature(id: &str) -> SimulatorFeatureId {
    SimulatorFeatureId::new(id)
}

pub(super) fn features(ids: &[&str]) -> BTreeSet<SimulatorFeatureId> {
    ids.iter().map(|id| feature(id)).collect()
}

pub(super) fn config(is_slim_enabled: bool, enabled: &[&str]) -> SimulatorProfileConfig {
    SimulatorProfileConfig { is_slim_enabled, enabled_features: features(enabled), ..Default::default() }
}

pub(super) fn succeeded(output: impl Into<String>) -> SimulatorCommandResult {
    SimulatorCommandResult {
        termination: SimulatorCommandTermination::Exited(0),
        standard_output: output.into(),
        standard_error: String::new(),
    }
}

pub(super) fn failed(reason: impl Into<String>) -> SimulatorCommandResult {
    SimulatorCommandResult {
        termination: SimulatorCommandTermination::Exited(1),
        standard_output: String::new(),
        standard_error: reason.into(),
    }
}

type Answer = Box<dyn Fn(&[String]) -> SimulatorCommandResult + Send + Sync>;

/// A command executor that answers from a closure and keeps the arguments it was given.
pub(super) struct ScriptedExecutor {
    answer: Answer,
    observed: Mutex<Vec<Vec<String>>>,
    in_flight: Mutex<(usize, usize)>,
}

impl ScriptedExecutor {
    pub fn new(answer: impl Fn(&[String]) -> SimulatorCommandResult + Send + Sync + 'static) -> Arc<Self> {
        Arc::new(Self { answer: Box::new(answer), observed: Mutex::default(), in_flight: Mutex::default() })
    }

    pub fn arguments(&self) -> Vec<Vec<String>> {
        self.observed.lock().unwrap().clone()
    }

    pub fn peak_concurrency(&self) -> usize {
        self.in_flight.lock().unwrap().1
    }
}

#[async_trait]
impl SimulatorCommandExecuting for ScriptedExecutor {
    async fn run(&self, command: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        self.observed.lock().unwrap().push(command.arguments.clone());
        {
            let mut flight = self.in_flight.lock().unwrap();
            flight.0 += 1;
            flight.1 = flight.1.max(flight.0);
        }
        tokio::task::yield_now().await;
        let result = (self.answer)(&command.arguments);
        self.in_flight.lock().unwrap().0 -= 1;
        Ok(result)
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        unreachable!("only finite Simulator commands are used")
    }
}

/// A `launchctl list` answer with a pid for each label.
pub(super) fn launchctl_list<'a>(running: impl IntoIterator<Item = &'a String>) -> SimulatorCommandResult {
    let mut lines = vec!["PID\tStatus\tLabel".to_owned()];
    lines.extend(running.into_iter().enumerate().map(|(index, label)| format!("{}\t0\t{label}", 101 + index)));
    succeeded(lines.join("\n"))
}

pub(super) fn print_disabled<'a>(disabled: impl IntoIterator<Item = &'a String>) -> SimulatorCommandResult {
    let body: Vec<String> = disabled.into_iter().map(|label| format!("\t\"{label}\" => disabled")).collect();
    succeeded(format!("system/ = {{\n{}\n}}", body.join("\n")))
}

pub(super) fn write_plist(path: &Path, value: plist::Value) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    value.to_file_xml(path).unwrap();
}

pub(super) fn dictionary<const N: usize>(entries: [(&str, plist::Value); N]) -> plist::Value {
    plist::Value::Dictionary(entries.into_iter().map(|(key, value)| (key.to_owned(), value)).collect())
}

/// A profile config that lives only in memory, so a test is about the code that reads it.
pub(super) struct InMemoryProfileConfiguration {
    config: Mutex<SimulatorProfileConfig>,
}

impl InMemoryProfileConfiguration {
    pub fn new(config: SimulatorProfileConfig) -> Arc<Self> {
        Arc::new(Self { config: Mutex::new(config) })
    }

    pub fn current(&self, udid: &str) -> SimulatorProfileSettings {
        self.config.lock().unwrap().settings(udid)
    }

    pub fn raised(&self, udid: &str) -> Vec<SimulatorFeatureNotice> {
        self.config.lock().unwrap().devices.get(udid).map(|device| device.notices.clone()).unwrap_or_default()
    }

    fn change(&self, udid: &str, change: impl FnOnce(&mut SimulatorProfileDeviceConfig)) -> SimulatorProfileSettings {
        let mut config = self.config.lock().unwrap();
        change(config.devices.entry(udid.to_owned()).or_default());
        config.settings(udid)
    }
}

#[async_trait]
impl SimulatorProfileConfiguring for InMemoryProfileConfiguration {
    async fn configuration(&self) -> SimulatorProfileConfig {
        self.config.lock().unwrap().clone()
    }

    async fn settings(&self, udid: &str) -> SimulatorProfileSettings {
        self.current(udid)
    }

    async fn set_feature(
        &self,
        feature: SimulatorFeatureId,
        enabled: bool,
        reason: &str,
        udid: &str,
    ) -> TrailResult<SimulatorProfileSettings> {
        Ok(self.change(udid, |device| {
            device.enablement_reasons.retain(|enablement| enablement.feature != feature);
            if enabled {
                device.enabled_features.insert(feature.clone());
                device.disabled_features.remove(&feature);
                device.notices.retain(|notice| notice.feature != feature);
                device.enablement_reasons.push(SimulatorFeatureEnablement::new(feature, reason));
            } else {
                device.enabled_features.remove(&feature);
                device.disabled_features.insert(feature);
            }
        }))
    }

    async fn set_slim(&self, enabled: bool, udid: Option<&str>) -> TrailResult<SimulatorProfileConfig> {
        match udid {
            Some(udid) => {
                self.change(udid, |device| device.is_slim_enabled = Some(enabled));
            }
            None => self.config.lock().unwrap().is_slim_enabled = enabled,
        }
        Ok(self.config.lock().unwrap().clone())
    }

    async fn set_device_features(
        &self,
        slim: bool,
        enabled: BTreeSet<SimulatorFeatureId>,
        reason: &str,
        udid: &str,
    ) -> TrailResult<SimulatorProfileSettings> {
        let global = self.config.lock().unwrap().enabled_features.clone();
        Ok(self.change(udid, |device| {
            device.is_slim_enabled = Some(slim);
            device.disabled_features = global.difference(&enabled).cloned().collect();
            device.enablement_reasons =
                enabled.iter().map(|id| SimulatorFeatureEnablement::new(id.clone(), reason)).collect();
            device.enabled_features = enabled;
        }))
    }

    async fn reset_device(&self, udid: &str) -> TrailResult<SimulatorProfileSettings> {
        self.config.lock().unwrap().devices.remove(udid);
        Ok(self.current(udid))
    }

    async fn notices(&self, udid: &str) -> Vec<SimulatorFeatureNotice> {
        self.raised(udid)
    }

    async fn raise_notice(&self, notice: SimulatorFeatureNotice, udid: &str) -> TrailResult<()> {
        self.change(udid, |device| {
            if !device.notices.iter().any(|known| known.feature == notice.feature) {
                device.notices.push(notice);
            }
        });
        Ok(())
    }

    async fn clear_notice(&self, feature: &SimulatorFeatureId, udid: &str) -> TrailResult<()> {
        self.change(udid, |device| device.notices.retain(|notice| &notice.feature != feature));
        Ok(())
    }
}
