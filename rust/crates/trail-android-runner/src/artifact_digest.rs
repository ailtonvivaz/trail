//! SHA-256 used while admitting Android Runner artifacts. It reads a file incrementally, so an APK
//! is never loaded into memory in full.

use std::fmt::Write as _;
use std::io::Read;
use std::path::Path;

use sha2::{Digest, Sha256};

pub struct AndroidRunnerArtifactDigest;

impl AndroidRunnerArtifactDigest {
    /// The lowercase hex digest of `data`.
    pub fn hex_digest(data: &[u8]) -> String {
        hex(&Sha256::digest(data))
    }

    /// The lowercase hex digest of a file. Blocks while it reads.
    pub fn hex_digest_of_file(file: &Path) -> std::io::Result<String> {
        let mut handle = std::fs::File::open(file)?;
        let mut hasher = Sha256::new();
        let mut chunk = vec![0; 1_048_576];
        loop {
            match handle.read(&mut chunk) {
                Ok(0) => break,
                Ok(read) => hasher.update(&chunk[..read]),
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                Err(error) => return Err(error),
            }
        }
        Ok(hex(&hasher.finalize()))
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().fold(String::with_capacity(bytes.len() * 2), |mut text, byte| {
        // Writing to a String cannot fail.
        let _ = write!(text, "{byte:02x}");
        text
    })
}
