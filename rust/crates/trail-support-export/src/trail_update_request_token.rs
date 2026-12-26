//! The one-time token that lets `trail update --confirm` ask Trail Desktop to install silently.
//!
//! A `trail://` link can be opened by any web page, so the link alone must not install anything. The
//! CLI writes a random token to a file in the runtime folder of the data home and puts it in the
//! link; the Desktop installs only when the link carries that token, the file is younger than
//! [`TOKEN_MAXIMUM_AGE`], and then deletes the file in every case. Only a process that can write the
//! user's data folder can produce it. The CLI and the Desktop resolve the folder with the same data
//! home rules.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use trail_host::HostError;
use trail_host::paths::TrailPaths;
use trail_host::secure_fs::{create_private_directory, write_private_file};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Install, "update-token");

pub const TOKEN_FILE_NAME: &str = "update-request-token";
/// How long an issued token stays valid.
pub const TOKEN_MAXIMUM_AGE: Duration = Duration::from_secs(120);
/// 32 random bytes in base64url without padding.
pub const TOKEN_LENGTH: usize = 43;

/// Whether `value` has the shape of an issued token (checked before any file is touched).
pub fn is_well_formed_token(value: &str) -> bool {
    value.len() == TOKEN_LENGTH
        && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

#[derive(Clone)]
pub struct TrailUpdateRequestToken {
    directory: PathBuf,
    now: Arc<dyn Fn() -> SystemTime + Send + Sync>,
}

impl TrailUpdateRequestToken {
    /// `directory` is the folder that holds the token file.
    pub fn new(directory: impl Into<PathBuf>, now: Arc<dyn Fn() -> SystemTime + Send + Sync>) -> Self {
        Self { directory: directory.into(), now }
    }

    /// The token file of the Trail whose data folder is `data_home`: `<data home>/runtime`.
    pub fn in_data_home(data_home: &Path) -> Self {
        Self::new(TrailPaths::new(data_home).runtime(), Arc::new(SystemTime::now))
    }

    pub fn file_path(&self) -> PathBuf {
        self.directory.join(TOKEN_FILE_NAME)
    }

    /// Writes a fresh token (readable only by this user, atomically, replacing any earlier one) and
    /// returns it.
    pub fn issue(&self) -> Result<String, HostError> {
        let mut bytes = [0_u8; 32];
        getrandom::fill(&mut bytes).map_err(|error| HostError::Unsafe(format!("random token: {error}")))?;
        let token = URL_SAFE_NO_PAD.encode(bytes);
        create_private_directory(&self.directory)?;
        let contents = format!("{token}\n{}\n", self.seconds_now().trunc() as i64);
        write_private_file(&self.file_path(), contents.as_bytes())?;
        Ok(token)
    }

    fn seconds_now(&self) -> f64 {
        (self.now)().duration_since(UNIX_EPOCH).map_or(0.0, |since| since.as_secs_f64())
    }

    /// True when `presented` matches the stored token and the token is fresh. The file is deleted in
    /// every case it was found, so a token works once.
    pub fn consume(&self, presented: &str) -> bool {
        if !is_well_formed_token(presented) {
            LOG.debug("Update token rejected: malformed", &[]);
            return false;
        }
        let file = self.file_path();
        let data = match fs::read(&file) {
            Ok(data) => data,
            Err(error) => {
                LOG.debug("Update token rejected: no readable token file", &[("error", LogValue::private(&error))]);
                return false;
            }
        };
        if let Err(error) = fs::remove_file(&file) {
            LOG.debug("Update token file could not be deleted", &[("error", LogValue::private(&error))]);
        }
        let text = String::from_utf8_lossy(&data);
        let lines: Vec<&str> = text.split('\n').filter(|line| !line.is_empty()).collect();
        let [token, issued] = lines[..] else {
            LOG.debug("Update token rejected: unreadable token file", &[]);
            return false;
        };
        let Ok(issued) = issued.parse::<i64>() else {
            LOG.debug("Update token rejected: unreadable token file", &[]);
            return false;
        };
        let age = self.seconds_now() - issued as f64;
        if !(0.0..=TOKEN_MAXIMUM_AGE.as_secs_f64()).contains(&age) {
            LOG.debug("Update token rejected: stale", &[("ageSeconds", LogValue::public(age as i64))]);
            return false;
        }
        if !constant_time_equal(token.as_bytes(), presented.as_bytes()) {
            LOG.debug("Update token rejected: mismatch", &[]);
            return false;
        }
        true
    }
}

fn constant_time_equal(left: &[u8], right: &[u8]) -> bool {
    left.len() == right.len() && left.iter().zip(right).fold(0, |difference, (a, b)| difference | (a ^ b)) == 0
}
