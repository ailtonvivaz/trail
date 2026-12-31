//! Xcode's `devicectl`: the iPhones CoreDevice is paired with, device preparation and app installation.

mod device_source;
mod installer;
#[cfg(test)]
mod tests;

use std::path::PathBuf;
use std::time::Duration;

pub(super) use device_source::{IosDevicectlDeviceSource, XcrunDevicectlLister};
pub(super) use installer::XcrunDevicectlInstaller;
use trail_base::TrailResult;
use trail_ios_toolchain::{SharedCommandExecutor, SimulatorCommand, SimulatorCommandTermination};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "devicectl");

const XCRUN: &str = "/usr/bin/xcrun";

/// How a `devicectl` command ended and what it wrote.
struct DevicectlOutput {
    termination: SimulatorCommandTermination,
    /// The `--json-output` file, when the command wrote one (a failure may write it too).
    json: Option<Vec<u8>>,
    standard_error: String,
}

/// Finds and runs `devicectl` (`xcrun --find devicectl`, then `xcrun devicectl <arguments>
/// --json-output <temp file>`). The one place that knows how; device discovery, preparation and installation share it.
struct XcrunDevicectl {
    executor: SharedCommandExecutor,
}

impl XcrunDevicectl {
    /// Whether `devicectl` is there (Xcode installed), bounded by `timeout`.
    async fn is_available(&self, timeout: Duration) -> TrailResult<bool> {
        let find = SimulatorCommand::new(XCRUN, ["--find", "devicectl"]);
        Ok(self.executor.run(find, timeout).await?.termination.succeeded())
    }

    /// Runs `devicectl <arguments> --json-output <temp file>`, no shell, and removes the file
    /// whatever happens. `timeout` is the hard bound of the process.
    async fn run(&self, arguments: Vec<String>, timeout: Duration) -> TrailResult<DevicectlOutput> {
        let output = OutputFile(std::env::temp_dir().join(format!("trail-devicectl-{}.json", uuid::Uuid::new_v4())));
        let arguments = std::iter::once("devicectl".to_owned())
            .chain(arguments)
            .chain(["--json-output".to_owned(), output.0.to_string_lossy().into_owned()]);
        let run = self.executor.run(SimulatorCommand::new(XCRUN, arguments), timeout).await?;
        Ok(DevicectlOutput { termination: run.termination, json: output.read(), standard_error: run.standard_error })
    }
}

/// The file one command writes its answer to, removed when the command is over or abandoned.
struct OutputFile(PathBuf);

impl OutputFile {
    fn read(&self) -> Option<Vec<u8>> {
        if !self.0.exists() {
            return None;
        }
        std::fs::read(&self.0)
            .inspect_err(|error| {
                LOG.debug("devicectl output file could not be read", &[("reason", LogValue::error(error))]);
            })
            .ok()
    }
}

impl Drop for OutputFile {
    fn drop(&mut self) {
        if !self.0.exists() {
            return;
        }
        if let Err(error) = std::fs::remove_file(&self.0) {
            LOG.debug("devicectl output file could not be removed", &[("reason", LogValue::error(&error))]);
        }
    }
}
