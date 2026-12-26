use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::Serialize;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use uuid::Uuid;

use super::ScenarioRun;

/// Where Runs live: `<root>/<runId>/run.json` and `<root>/<runId>/steps/`.
#[derive(Debug, Clone)]
pub struct ScenarioRunStore {
    pub root: PathBuf,
}

impl ScenarioRunStore {
    pub const RUN_FILE: &'static str = "run.json";
    pub const STEPS_FOLDER: &'static str = "steps";

    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    /// Run ids are canonical lowercase UUIDs (what `ScenarioRunner` callers create); anything else
    /// (`../x`) never becomes a path.
    pub fn is_valid_run_id(run_id: &str) -> bool {
        Uuid::try_parse(run_id).is_ok_and(|uuid| uuid.hyphenated().to_string() == run_id)
    }

    pub fn directory(&self, run_id: &str) -> PathBuf {
        self.root.join(run_id)
    }

    pub fn prepare(&self, run_id: &str) -> io::Result<PathBuf> {
        let directory = self.directory(run_id);
        fs::create_dir_all(directory.join(Self::STEPS_FOLDER))?;
        Ok(directory)
    }

    /// Atomic: a reader never sees half a run.json.
    pub fn write(&self, run: &ScenarioRun) -> io::Result<()> {
        write_atomically(&self.directory(&run.id).join(Self::RUN_FILE), &Self::encode(run)?)
    }

    pub fn read(&self, run_id: &str) -> TrailResult<ScenarioRun> {
        if !Self::is_valid_run_id(run_id) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "A Run id is a lowercase UUID."));
        }
        let unreadable = || TrailError::new(TrailErrorCode::Internal, "The Run could not be read.");
        let data = fs::read(self.directory(run_id).join(Self::RUN_FILE)).map_err(|_| unreadable())?;
        serde_json::from_slice(&data).map_err(|_| unreadable())
    }

    /// Writes one evidence file and returns its path relative to the Run directory.
    pub(crate) fn write_evidence(&self, data: &[u8], run_id: &str, name: &str) -> io::Result<String> {
        let relative = format!("{}/{name}", Self::STEPS_FOLDER);
        write_atomically(&self.directory(run_id).join(&relative), data)?;
        Ok(relative)
    }

    /// Pretty JSON with sorted keys.
    pub(crate) fn encode(value: &impl Serialize) -> io::Result<Vec<u8>> {
        let sorted = serde_json::to_value(value)?;
        Ok(serde_json::to_vec_pretty(&sorted)?)
    }
}

fn write_atomically(path: &Path, data: &[u8]) -> io::Result<()> {
    let temporary = path.with_extension(format!("tmp-{}", Uuid::new_v4()));
    fs::write(&temporary, data)?;
    fs::rename(&temporary, path).inspect_err(|_| {
        // The failure to move is the one reported; a leftover temporary is harmless.
        let _ = fs::remove_file(&temporary);
    })
}
