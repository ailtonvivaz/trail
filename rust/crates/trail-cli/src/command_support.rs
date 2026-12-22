//! What several commands do the same way.

use std::path::{Component, Path, PathBuf};

use trail_base::TrailErrorDetail;
use trail_client::{
    TrailClientError, TrailClientErrorCode, ClientIdentityDetector, TrailClientResult, session_device_selector,
};

use crate::environment::CommandEnvironment;

/// The selector of the device a command acts on: `--device`, else the session's default.
pub(crate) fn select_device(explicit: Option<&str>, environment: &dyn CommandEnvironment) -> TrailClientResult<String> {
    if environment
        .variable("TRAIL_SESSION_ID")
        .is_some_and(|session| !ClientIdentityDetector::is_valid_session_id(&session))
    {
        return Err(TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "TRAIL_SESSION_ID must contain 1–64 ASCII letters, digits, dots, underscores or hyphens.",
        ));
    }
    session_device_selector(
        explicit,
        environment.variable("TRAIL_DEVICE").as_deref(),
        environment.client_instance_id().as_deref(),
        "--device",
    )
}

/// The refusal of an effect the person has not said yes to.
pub(crate) fn confirmation_required(message: &str, effect: &str, summary: impl Into<String>) -> TrailClientError {
    let mut error = TrailClientError::new(TrailClientErrorCode::ConfirmationRequired, message);
    error.details = vec![TrailErrorDetail::new("effect", effect), TrailErrorDetail::new("summary", summary.into())];
    error
}

/// The shortest text that reads back as the same number, always with a fraction.
pub(crate) fn swift_double(value: f64) -> String {
    if value.is_nan() {
        return "nan".to_owned();
    }
    format!("{value:?}")
}

/// A number as a person reads it: no trailing `.0`.
pub(crate) fn plain_number(value: f64) -> String {
    let text = swift_double(value);
    text.strip_suffix(".0").map_or_else(|| text.clone(), str::to_owned)
}

/// Where an output file goes: `path` made absolute against the current directory, with `.` and
/// `..` resolved. It must name a file.
pub(crate) fn absolute_output_path(path: &str, current_directory: &Path) -> TrailClientResult<PathBuf> {
    if path.is_empty() {
        let mut error = TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "The screenshot output path must not be empty.",
        );
        error.details = vec![TrailErrorDetail::new("field", "outputPath")];
        return Err(error);
    }
    let names_directory = path.ends_with(std::path::is_separator)
        || matches!(Path::new(path).components().next_back(), Some(Component::ParentDir | Component::CurDir));
    let mut candidate = PathBuf::new();
    for component in current_directory.join(path).components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                candidate.pop();
            }
            other => candidate.push(other),
        }
    }
    if names_directory {
        let mut error = TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "The screenshot output path must identify a file.",
        );
        error.details = vec![TrailErrorDetail::new("outputPath", candidate.display().to_string())];
        return Err(error);
    }
    Ok(candidate)
}
