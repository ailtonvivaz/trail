//! Unpacking the SDK's archives in process: package zips and device-art tarballs.

use std::fs::File;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::files;
use crate::host_files;

#[derive(Debug, thiserror::Error)]
pub enum ExtractError {
    #[error("no space left on device")]
    Disk,
    #[error("cancelled")]
    Cancelled,
    /// The archive cannot be read, or one of its entries cannot be written.
    #[error("{0}")]
    Failed(String),
}

impl From<std::io::Error> for ExtractError {
    fn from(error: std::io::Error) -> Self {
        if files::is_out_of_space(&error) { Self::Disk } else { Self::Failed(error.to_string()) }
    }
}

impl From<zip::result::ZipError> for ExtractError {
    fn from(error: zip::result::ZipError) -> Self {
        match error {
            zip::result::ZipError::Io(error) => error.into(),
            other => Self::Failed(other.to_string()),
        }
    }
}

/// Unpacks a package archive into an existing folder. Blocks; checks `cancelled` as it goes.
pub trait ArchiveExtractor: Send + Sync {
    fn extract(&self, archive: &Path, into: &Path, cancelled: &AtomicBool) -> Result<(), ExtractError>;
}

/// Zip archives (ZIP64 included), keeping executable bits and symbolic links. An entry or a link
/// that would leave the target folder fails the extraction.
#[derive(Debug, Clone, Copy, Default)]
pub struct ZipExtractor;

/// The plain path of an entry: relative, without `..`.
fn entry_path(name: &str) -> Result<PathBuf, ExtractError> {
    let unsafe_entry = || ExtractError::Failed("an entry leaves the target folder".to_owned());
    let mut path = PathBuf::new();
    for component in Path::new(name).components() {
        match component {
            Component::Normal(part) => path.push(part),
            Component::CurDir => {}
            _ => return Err(unsafe_entry()),
        }
    }
    Ok(path)
}

/// Whether a link at `link` (relative to the target) pointing to `target` stays inside the link's
/// top folder, which is what moves into the SDK.
fn stays_inside(link: &Path, target: &str) -> bool {
    let mut resolved: Vec<_> = link.parent().into_iter().flat_map(Path::components).collect();
    for component in Path::new(target).components() {
        match component {
            Component::Normal(_) => resolved.push(component),
            Component::CurDir => {}
            Component::ParentDir => {
                if resolved.pop().is_none() {
                    return false;
                }
            }
            _ => return false,
        }
    }
    link.components().count() > 1 && resolved.first() == link.components().next().as_ref()
}

fn copy(from: &mut impl Read, to: &mut impl Write, cancelled: &AtomicBool) -> Result<(), ExtractError> {
    let mut buffer = vec![0; 1 << 16];
    loop {
        if cancelled.load(Ordering::SeqCst) {
            return Err(ExtractError::Cancelled);
        }
        let count = from.read(&mut buffer)?;
        if count == 0 {
            return Ok(());
        }
        to.write_all(&buffer[..count])?;
    }
}

impl ArchiveExtractor for ZipExtractor {
    fn extract(&self, archive: &Path, into: &Path, cancelled: &AtomicBool) -> Result<(), ExtractError> {
        let mut zip = zip::ZipArchive::new(File::open(archive)?)?;
        // Links are made after every file, so no file is ever written through one.
        let mut links: Vec<(PathBuf, String)> = Vec::new();
        for index in 0..zip.len() {
            if cancelled.load(Ordering::SeqCst) {
                return Err(ExtractError::Cancelled);
            }
            let mut entry = zip.by_index(index)?;
            let path = entry_path(&entry.name()?)?;
            if path.as_os_str().is_empty() {
                continue;
            }
            let destination = into.join(&path);
            if entry.is_dir() {
                std::fs::create_dir_all(&destination)?;
                continue;
            }
            if let Some(parent) = destination.parent() {
                std::fs::create_dir_all(parent)?;
            }
            if entry.is_symlink() {
                let mut target = String::new();
                entry.read_to_string(&mut target)?;
                if !stays_inside(&path, &target) {
                    return Err(ExtractError::Failed("a link leaves the target folder".to_owned()));
                }
                links.push((path, target));
                continue;
            }
            let mode = entry.unix_mode();
            copy(&mut entry, &mut File::create(&destination)?, cancelled)?;
            if let Some(mode) = mode {
                host_files::set_mode(&destination, mode & 0o777)?;
            }
        }
        for (path, target) in &links {
            let destination = into.join(path);
            if destination.parent().is_some_and(|parent| !is_plain_directory(into, parent)) {
                return Err(ExtractError::Failed("a link is under another link".to_owned()));
            }
            host_files::symlink(target, &destination)?;
        }
        // A chain of links can point outside even when each one looks contained.
        let root = std::fs::canonicalize(into)?;
        for (path, _) in &links {
            match std::fs::canonicalize(into.join(path)) {
                Ok(resolved) if resolved.starts_with(&root) && resolved != root => {}
                Ok(_) => return Err(ExtractError::Failed("a link leaves the target folder".to_owned())),
                // A link to something the archive does not hold leads nowhere.
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
        }
        Ok(())
    }
}

/// Whether every folder from `root` down to `directory` is a real folder, not a link.
fn is_plain_directory(root: &Path, directory: &Path) -> bool {
    directory
        .ancestors()
        .take_while(|ancestor| *ancestor != root)
        .all(|ancestor| std::fs::symlink_metadata(ancestor).is_ok_and(|metadata| metadata.is_dir()))
}

/// Unpacks a `.tar.gz`; an entry that would leave the target fails it.
pub(crate) fn extract_tar_gz(archive: &Path, into: &Path) -> Result<(), ExtractError> {
    let mut tar = tar::Archive::new(flate2::read::GzDecoder::new(File::open(archive)?));
    for entry in tar.entries()? {
        if !entry?.unpack_in(into)? {
            return Err(ExtractError::Failed("an entry leaves the target folder".to_owned()));
        }
    }
    Ok(())
}
