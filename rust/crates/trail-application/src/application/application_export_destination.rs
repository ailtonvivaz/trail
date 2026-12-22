//! Where an app export lands: a folder on this computer that exists (or is created) and holds none
//! of the files the export is about to write. An export never overwrites.

use std::path::{Path, PathBuf};

use trail_base::{TrailError, TrailErrorCode, TrailResult};

pub struct ApplicationExportDestination;

impl ApplicationExportDestination {
    pub fn prepare(directory: &Path, files: &[PathBuf]) -> TrailResult<()> {
        let invalid = |message: &str| {
            TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", "destination")
        };
        std::fs::create_dir_all(directory).map_err(|error| {
            invalid("The export destination folder could not be created.")
                .detail("cause", error.to_string())
        })?;
        if let Some(existing) = files.iter().find(|file| file.exists()) {
            return Err(
                invalid("The export destination already has a file with this name.")
                    .detail("path", existing.display().to_string()),
            );
        }
        Ok(())
    }
}
