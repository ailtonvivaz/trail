//! Small rules the traffic code shares: text, JSON, URLs, PEM, wall time and atomic files.

pub(crate) mod pem;
pub(crate) mod swift_json;
pub(crate) mod text;
pub(crate) mod url_components;

use std::fmt;
use std::io::Write;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "network-artifacts");

/// The wall clock as `2026-08-04T12:34:56.789Z`: UTC, milliseconds rounded to the nearest.
pub(crate) fn wall_clock() -> String {
    format_wall_clock(SystemTime::now())
}

pub(crate) fn format_wall_clock(instant: SystemTime) -> String {
    let since_epoch = instant.duration_since(UNIX_EPOCH).unwrap_or_default();
    let milliseconds = (since_epoch.as_nanos() + 500_000) / 1_000_000;
    let seconds = i64::try_from(milliseconds / 1_000).unwrap_or(i64::MAX);
    let fraction = milliseconds % 1_000;
    match time::OffsetDateTime::from_unix_timestamp(seconds) {
        Ok(date) => format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{fraction:03}Z",
            date.year(),
            u8::from(date.month()),
            date.day(),
            date.hour(),
            date.minute(),
            date.second()
        ),
        // Beyond the calendar `time` represents: the epoch says so rather than a wrong date.
        Err(_) => "1970-01-01T00:00:00.000Z".to_owned(),
    }
}

/// Writes `contents` to a temporary file next to `path` and renames it into place, so a reader
/// sees the old file or the new one, never part of one.
pub(crate) fn atomic_write(path: &Path, contents: &[u8]) -> std::io::Result<()> {
    let directory = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let temporary = directory.join(format!(".{name}.{}.tmp", uuid::Uuid::new_v4().simple()));
    let result = (|| {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(&temporary)?;
        file.write_all(contents)?;
        file.sync_all()?;
        std::fs::rename(&temporary, path)
    })();
    if result.is_err()
        && let Err(error) = std::fs::remove_file(&temporary)
        && error.kind() != std::io::ErrorKind::NotFound
    {
        // The write already failed; the hidden temporary file is skipped by every listing.
        LOG.debug(
            "Temporary file was not removed after a failed write",
            &[("path", LogValue::private(temporary.display())), ("error", LogValue::error(&error))],
        );
    }
    result
}

/// Blocking work stopped before it finished because the runtime is shutting down.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct BlockingInterrupted;

impl fmt::Display for BlockingInterrupted {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("the runtime stopped before blocking work finished")
    }
}

impl std::error::Error for BlockingInterrupted {}

/// Runs file work on Tokio's blocking pool, so it never holds up a runtime thread. A panic in
/// the work resumes in the caller.
pub(crate) async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> Result<T, BlockingInterrupted> {
    match tokio::task::spawn_blocking(work).await {
        Ok(value) => Ok(value),
        Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
        Err(_) => Err(BlockingInterrupted),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn wall_clock_rounds_to_the_nearest_millisecond() {
        let at = |seconds: f64| UNIX_EPOCH + Duration::from_secs_f64(seconds);
        assert_eq!(format_wall_clock(at(1_793_453_674.445_999_9)), "2026-10-31T13:34:34.446Z");
        assert_eq!(format_wall_clock(at(1_793_453_674.999_9)), "2026-10-31T13:34:35.000Z");
        assert_eq!(format_wall_clock(at(0.0004)), "1970-01-01T00:00:00.000Z");
        assert_eq!(format_wall_clock(at(0.0006)), "1970-01-01T00:00:00.001Z");
    }

    #[test]
    fn an_atomic_write_replaces_the_whole_file() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("index.json");
        atomic_write(&path, b"first").unwrap();
        atomic_write(&path, b"second").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"second");
        assert_eq!(std::fs::read_dir(directory.path()).unwrap().count(), 1);
    }
}
