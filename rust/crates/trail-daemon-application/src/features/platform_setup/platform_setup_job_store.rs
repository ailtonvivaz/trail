//! Where the daemon keeps the last setup job of each platform: `platform-setup/jobs.json` under
//! its data folder. Each save is atomic.
//!
//! A job found without an outcome was running when the daemon stopped: loading marks it
//! `interrupted` and writes that back, so the next start never sees a phantom live job.

use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{PlatformSetupJobState, PlatformSetupOutcome};
use trail_host::DaemonSecureFile;
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "platform-setup-store");

pub struct PlatformSetupJobStore {
    file: PathBuf,
    cached: Mutex<Option<Vec<PlatformSetupJobState>>>,
}

impl PlatformSetupJobStore {
    pub fn new(data_directory: &Path) -> Self {
        Self { file: data_directory.join("platform-setup").join("jobs.json"), cached: Mutex::new(None) }
    }

    fn cached(&self) -> MutexGuard<'_, Option<Vec<PlatformSetupJobState>>> {
        self.cached.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn load(&self) -> Vec<PlatformSetupJobState> {
        let mut cached = self.cached();
        if let Some(jobs) = cached.as_ref() {
            return jobs.clone();
        }
        let mut jobs = self.read();
        let mut changed = false;
        for job in jobs.iter_mut().filter(|job| job.outcome.is_none()) {
            job.outcome = Some(PlatformSetupOutcome::Interrupted {});
            job.bytes_per_second = None;
            changed = true;
        }
        *cached = Some(jobs.clone());
        if changed && let Err(error) = self.write(&jobs) {
            LOG.warning("Interrupted setup jobs could not be written back", &[("reason", LogValue::error(&error))]);
        }
        jobs
    }

    pub fn save(&self, jobs: &[PlatformSetupJobState]) -> TrailResult<()> {
        let mut cached = self.cached();
        self.write(jobs)?;
        *cached = Some(jobs.to_vec());
        Ok(())
    }

    fn write(&self, jobs: &[PlatformSetupJobState]) -> TrailResult<()> {
        let failed = |cause: String| {
            TrailError::new(TrailErrorCode::Internal, "Could not save the platform setup jobs.")
                .detail("path", self.file.display().to_string())
                .detail("cause", cause)
        };
        // Through a value: its keys are written sorted.
        let value = serde_json::to_value(jobs).map_err(|error| failed(error.to_string()))?;
        let bytes = serde_json::to_vec_pretty(&value).map_err(|error| failed(error.to_string()))?;
        DaemonSecureFile::write_atomically(&bytes, &self.file).map_err(|error| failed(error.to_string()))
    }

    fn read(&self) -> Vec<PlatformSetupJobState> {
        let jobs = std::fs::read(&self.file).map_err(|error| (error.kind(), error.to_string())).and_then(|bytes| {
            serde_json::from_slice(&bytes).map_err(|error| (ErrorKind::InvalidData, error.to_string()))
        });
        match jobs {
            Ok(jobs) => jobs,
            Err((ErrorKind::NotFound, _)) => Vec::new(),
            Err((_, reason)) => {
                LOG.warning(
                    "Platform setup jobs could not be read; starting without them",
                    &[
                        ("path", LogValue::private(&self.file.display().to_string())),
                        ("reason", LogValue::private(&reason)),
                    ],
                );
                Vec::new()
            }
        }
    }
}
