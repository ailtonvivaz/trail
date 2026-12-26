//! A short, stable stand-in for a value of the user's: the same app gives the same hash on every
//! line of this installation, so a log can follow it without saying which app it is.
//!
//! The key is random per installation and never leaves it (it lives in the data folder, outside
//! `logs/`), so a hash cannot be reversed by hashing a guess.

use hmac::{Hmac, Mac};
use sha2::Sha256;
use std::fs;
use std::io::{self, Write};
use std::path::Path;
use std::sync::{Mutex, OnceLock};

type Key = [u8; 32];

fn key() -> &'static Mutex<Key> {
    static KEY: OnceLock<Mutex<Key>> = OnceLock::new();
    // Without randomness the process still logs: an all-zero key keeps hashes consistent, and the
    // system's random source failing is reported by everything else that needs it.
    KEY.get_or_init(|| Mutex::new(fresh_key().unwrap_or_default()))
}

fn fresh_key() -> io::Result<Key> {
    let mut bytes = [0; 32];
    getrandom::fill(&mut bytes).map_err(|_| io::Error::other("no system randomness"))?;
    Ok(bytes)
}

/// Uses this installation's key, kept at `file`, creating it the first time. Processes that start
/// together agree on one key: the file is created whole, readable only by the user, and a process
/// that loses the race reads the winner's.
pub fn use_installation_key(file: &Path) {
    match read_or_create_key(file) {
        Ok(stored) => *key().lock().unwrap_or_else(std::sync::PoisonError::into_inner) = stored,
        // The process keeps its random key: hashes still hide the value, they only stop matching
        // other processes' lines.
        Err(error) => {
            eprintln!("[trail] the log hash key could not be stored ({:?}); hashes are per process", error.kind());
        }
    }
}

fn read_key(file: &Path) -> io::Result<Key> {
    fs::read(file)?.try_into().map_err(|_| io::Error::from(io::ErrorKind::InvalidData))
}

#[cfg(windows)]
fn create_private_file(path: &Path) -> io::Result<fs::File> {
    trail_windows::create_private_file(path)
}

#[cfg(not(windows))]
fn create_private_file(path: &Path) -> io::Result<fs::File> {
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

fn read_or_create_key(file: &Path) -> io::Result<Key> {
    if let Ok(existing) = read_key(file) {
        return Ok(existing);
    }
    let folder = file.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let name = file.file_name().ok_or(io::ErrorKind::InvalidInput)?.to_string_lossy();
    fs::create_dir_all(folder)?;
    let draft =
        folder.join(format!(".{name}.{}", uuid::Uuid::from_bytes(fresh_key()?[..16].try_into().unwrap_or_default())));
    let fresh = fresh_key()?;
    create_private_file(&draft)?.write_all(&fresh)?;
    // A hard link never replaces: exactly one process creates the key.
    let linked = fs::hard_link(&draft, file);
    if let Err(error) = fs::remove_file(&draft) {
        eprintln!("[trail] a draft of the log hash key was left behind ({:?})", error.kind());
    }
    match linked {
        Ok(()) => Ok(fresh),
        Err(_) => read_key(file),
    }
}

/// Eight hex digits.
pub fn digest(value: &str) -> String {
    let key = *key().lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(&key).expect("HMAC takes a key of any length");
    mac.update(value.as_bytes());
    mac.finalize().into_bytes()[..4].iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn processes_that_start_together_agree_on_one_private_key() {
        let folder = tempfile::tempdir().unwrap();
        let file = folder.path().join("data/log-hash-key");
        let keys: Vec<Key> = std::thread::scope(|scope| {
            let racers: Vec<_> = (0..8).map(|_| scope.spawn(|| read_or_create_key(&file).unwrap())).collect();
            racers.into_iter().map(|racer| racer.join().unwrap()).collect()
        });
        assert!(keys.iter().all(|key| *key == keys[0]));
        assert_eq!(read_key(&file).unwrap(), keys[0]);
        assert_eq!(fs::read_dir(file.parent().unwrap()).unwrap().count(), 1, "a draft was left behind");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
        }
    }

    #[test]
    fn a_damaged_key_is_reported_not_replaced() {
        let folder = tempfile::tempdir().unwrap();
        let file = folder.path().join("log-hash-key");
        fs::write(&file, b"short").unwrap();
        assert_eq!(read_or_create_key(&file).unwrap_err().kind(), io::ErrorKind::InvalidData);
        assert_eq!(fs::read(&file).unwrap(), b"short");
    }

    #[test]
    fn a_digest_is_eight_hex_digits_and_stable() {
        assert_eq!(digest("com.example.app"), digest("com.example.app"));
        assert_ne!(digest("com.example.app"), digest("com.example.other"));
        assert_eq!(digest("x").len(), 8);
    }
}
