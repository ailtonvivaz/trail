use std::collections::HashMap;

use trail_device::SimulatorProfileConfig;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

/// Reads the environment switch that seeds a Trail with no profile config yet.
///
/// `TRAIL_SIMULATOR_SLIM=off|on` (`stock`, `lean` and `minimal` are also read: the first is off,
/// the others on). Anything else keeps the default, with a debug line. Once the config document
/// exists, it is the only source of truth and this is not consulted again.
pub struct SimulatorSlimEnvironment;

impl SimulatorSlimEnvironment {
    pub const VARIABLE: &'static str = "TRAIL_SIMULATOR_SLIM";

    pub fn seed_config(environment: &HashMap<String, String>) -> SimulatorProfileConfig {
        let Some(raw) = environment.get(Self::VARIABLE).map(|value| value.trim().to_lowercase()) else {
            return SimulatorProfileConfig::default();
        };
        let slim = |is_slim_enabled| SimulatorProfileConfig { is_slim_enabled, ..SimulatorProfileConfig::default() };
        match raw.as_str() {
            "" => SimulatorProfileConfig::default(),
            "off" | "stock" | "0" | "false" => slim(false),
            "on" | "1" | "true" | "lean" | "minimal" => slim(true),
            _ => {
                LOG.debug(
                    "TRAIL_SIMULATOR_SLIM is not a profile; keeping the default (slim on)",
                    &[("value", LogValue::private(&raw))],
                );
                SimulatorProfileConfig::default()
            }
        }
    }

    /// The seed this process's own environment gives.
    pub fn seed_config_from_process() -> SimulatorProfileConfig {
        let environment = std::env::var(Self::VARIABLE)
            .ok()
            .map(|value| (Self::VARIABLE.to_owned(), value))
            .into_iter()
            .collect();
        Self::seed_config(&environment)
    }
}
