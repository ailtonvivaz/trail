use trail_logging::{Area, LogValue, Logger};

use crate::native::process::{executable_path, process_exists};

static LOG: Logger = Logger::new(Area::Ios, "process");

/// Simulator apps are processes of the host: the handshake's pid is checked here, not with a
/// command spawned inside the Simulator (its runtime has no `/bin/kill` or `/bin/sh`), and the
/// executable must live in this Simulator's data so a reused pid cannot pass.
pub struct IosSimulatorHostProcess;

impl IosSimulatorHostProcess {
    pub fn is_alive(process_id: i64, native_identifier: &str) -> bool {
        let Some(pid) = i32::try_from(process_id).ok().filter(|pid| *pid > 0) else { return false };
        if !process_exists(pid) {
            return false;
        }
        match executable_path(pid) {
            Ok(path) => path.contains(&format!("/{native_identifier}/")),
            Err(error) => {
                LOG.debug(
                    "Simulator process path unavailable; liveness from kill only",
                    &[("pid", LogValue::id(process_id)), ("cause", LogValue::error(&error))],
                );
                true
            }
        }
    }
}
