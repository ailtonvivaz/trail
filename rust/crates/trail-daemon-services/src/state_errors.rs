//! The error of a document that could not be saved.

use std::fmt::Display;
use std::path::Path;

use trail_base::{TrailError, TrailErrorCode};

pub(crate) fn could_not_save(what: &str, path: &Path, cause: &dyn Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, format!("Could not save the {what}."))
        .detail("path", path.display().to_string())
        .detail("cause", cause.to_string())
}
