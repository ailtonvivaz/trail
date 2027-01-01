//! Install the pinned upstream distribution in a private sibling of its final directory.
//! Only the setup future can publish it. A cancelled background extraction owns just its staging area.
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::unix::fs::{OpenOptionsExt, symlink};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use flate2::read::GzDecoder;
use rustix::fs::{CWD, RenameFlags, renameat_with};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncSeekExt, AsyncWriteExt};
use tokio_util::sync::CancellationToken;
use trail_device::{
    PlatformSetupFailureClass as Class, PlatformSetupPhase, PlatformSetupProgress, PlatformSetupProgressSink,
    PlatformSetupRunError, PlatformSetupRunFailure as Failure,
};

use super::storage::Package;

pub(crate) const DIRECTORY: &str = "apksim-0.105.0-macos-arm64";
pub(crate) const URL: &str =
    "https://github.com/aglose/apksim/releases/download/v0.105.0/apksim-0.105.0-macos-arm64.tar.gz";
pub(crate) const DOWNLOAD_BYTES: i64 = 319_028_369;
pub(crate) const PEAK_BYTES: i64 = 900_000_000;
const SHA256: &str = "072e066ab9b8d5e5e381006cb3c7054a2636a505054d7f205a36857d79d45b14";

fn failure(class: Class, detail: impl ToString) -> Failure {
    PlatformSetupRunError::failed(class, detail.to_string()).into()
}

fn disk(error: impl ToString) -> Failure {
    failure(Class::Disk, error)
}

fn integrity(error: impl ToString) -> Failure {
    failure(Class::Integrity, error)
}

fn transport(error: reqwest::Error) -> Failure {
    failure(if error.is_timeout() { Class::Timeout } else { Class::Network }, error.without_url())
}

pub(crate) async fn install(root: &Path, progress: PlatformSetupProgressSink) -> Result<(), Failure> {
    trail_host::secure_fs::create_directory_in_shared_place(root).map_err(disk)?;
    let archive = download(root, &progress).await?;
    progress(PlatformSetupProgress::new(PlatformSetupPhase::Installing));
    let stage = tempfile::Builder::new().prefix(".install-").tempdir_in(root).map_err(disk)?;
    let cancel = CancellationToken::new();
    let _guard = cancel.clone().drop_guard();
    let stage = tokio::task::spawn_blocking(move || {
        extract(GzDecoder::new(archive), stage.path(), &cancel)?;
        Package::pinned(stage.path().join(DIRECTORY).join("apksim")).verify().map_err(integrity)?;
        Ok::<_, Failure>(stage)
    })
    .await
    .map_err(|error| failure(Class::Tool, error))??;
    promote(stage.path(), root)
}

fn promote(stage: &Path, root: &Path) -> Result<(), Failure> {
    renameat_with(CWD, stage.join(DIRECTORY), CWD, root.join(DIRECTORY), RenameFlags::NOREPLACE).map_err(disk)
}

/// GitHub serves the archive through a signed redirect. Never store that URL or follow a redirect
/// to an arbitrary origin. The digest covers the exact compressed bytes, before parsing any entry.
async fn download(root: &Path, progress: &PlatformSetupProgressSink) -> Result<File, Failure> {
    let client = reqwest::Client::builder()
        .https_only(true)
        .connect_timeout(Duration::from_secs(30))
        .read_timeout(Duration::from_secs(60))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            let url = attempt.url();
            if attempt.previous().len() == 1
                && url.scheme() == "https"
                && url.host_str() == Some("release-assets.githubusercontent.com")
                && url.port().is_none()
                && url.username().is_empty()
                && url.password().is_none()
            {
                attempt.follow()
            } else {
                attempt.stop()
            }
        }))
        .build()
        .map_err(transport)?;
    let mut response =
        client.get(URL).header(reqwest::header::ACCEPT_ENCODING, "identity").send().await.map_err(transport)?;
    if response.status() != reqwest::StatusCode::OK {
        return Err(failure(Class::Server, response.status()));
    }
    if response.content_length().is_some_and(|size| size != DOWNLOAD_BYTES as u64) {
        return Err(integrity("Unexpected archive length"));
    }
    let file = tokio::fs::File::from_std(tempfile::tempfile_in(root).map_err(disk)?);
    let mut output = tokio::io::BufWriter::with_capacity(1 << 20, file);
    let mut digest = Sha256::new();
    let mut done = 0;
    let mut reported = 0;
    let mut report = PlatformSetupProgress::new(PlatformSetupPhase::Downloading);
    report.bytes_total = Some(DOWNLOAD_BYTES);
    report.bytes_done = Some(0);
    progress(report.clone());
    while let Some(chunk) = response.chunk().await.map_err(transport)? {
        done += chunk.len() as i64;
        if done > DOWNLOAD_BYTES {
            return Err(integrity("Archive exceeds the release size"));
        }
        digest.update(&chunk);
        output.write_all(&chunk).await.map_err(disk)?;
        if done - reported >= 1 << 20 || done == DOWNLOAD_BYTES {
            reported = done;
            report.bytes_done = Some(done);
            progress(report.clone());
        }
    }
    verify_download(done, digest)?;
    output.rewind().await.map_err(disk)?;
    Ok(output.into_inner().into_std().await)
}

fn verify_download(done: i64, digest: Sha256) -> Result<(), Failure> {
    if done != DOWNLOAD_BYTES || format!("{:x}", digest.finalize()) != SHA256 {
        return Err(integrity("Archive does not match the pinned release"));
    }
    Ok(())
}

fn checked_path(path: &Path) -> Result<(), Failure> {
    if !path.starts_with(DIRECTORY) || !path.components().all(|part| matches!(part, Component::Normal(_))) {
        return Err(integrity("Unexpected archive path"));
    }
    Ok(())
}

/// The bundled JRE shares license files between modules. Only these links are part of the release.
fn license_link(path: &Path, target: &Path) -> Result<PathBuf, Failure> {
    let legal = Path::new(DIRECTORY).join("work/jre/legal");
    let relative = path.strip_prefix(&legal).map_err(integrity)?;
    let file = relative.file_name().and_then(|name| name.to_str()).ok_or_else(|| integrity("Missing notice name"))?;
    if relative.components().count() != 2
        || !matches!(file, "ADDITIONAL_LICENSE_INFO" | "ASSEMBLY_EXCEPTION" | "LICENSE" | "cldr.md")
        || target != Path::new("../java.base").join(file)
    {
        return Err(integrity("Unexpected archive link"));
    }
    Ok(legal.join("java.base").join(file))
}

fn extract(input: impl Read, stage: &Path, cancel: &CancellationToken) -> Result<(), Failure> {
    let mut archive = tar::Archive::new(input);
    let mut remaining = (PEAK_BYTES - DOWNLOAD_BYTES) as u64;
    let mut links = Vec::new();
    for entry in archive.entries().map_err(integrity)? {
        if cancel.is_cancelled() {
            return Err(failure(Class::Tool, "Installation cancelled"));
        }
        let mut entry = entry.map_err(integrity)?;
        let path = entry.path().map_err(integrity)?.into_owned();
        checked_path(&path)?;
        let output = stage.join(&path);
        let kind = entry.header().entry_type();
        if kind.is_dir() {
            fs::create_dir_all(&output).map_err(disk)?;
        } else if kind.is_file() {
            let size = entry.size();
            remaining = remaining.checked_sub(size).ok_or_else(|| integrity("Expanded archive exceeds size limit"))?;
            let mode = if entry.header().mode().map_err(integrity)? & 0o111 != 0 { 0o700 } else { 0o600 };
            let mut file = File::options().write(true).create_new(true).mode(mode).open(output).map_err(disk)?;
            if io::copy(&mut entry, &mut file).map_err(disk)? != size {
                return Err(integrity("Incomplete archive entry"));
            }
        } else if kind.is_symlink() {
            let target = entry.link_name().map_err(integrity)?.ok_or_else(|| integrity("Missing link target"))?;
            let original = license_link(&path, &target)?;
            links.push((output, target.into_owned(), stage.join(original)));
        } else {
            return Err(integrity("Unsupported archive entry type"));
        }
    }
    // No archive write can traverse a symlink, including a link to a directory in the same tree.
    for (output, target, original) in links {
        if !fs::symlink_metadata(original).map_err(integrity)?.is_file() {
            return Err(integrity("Invalid license target"));
        }
        symlink(target, output).map_err(disk)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tar::{Builder, EntryType, Header};

    fn archive(target: &str) -> Vec<u8> {
        let mut builder = Builder::new(Vec::new());
        let legal = Path::new(DIRECTORY).join("work/jre/legal");
        for module in ["java.xml", "java.base"] {
            let mut header = Header::new_gnu();
            header.set_entry_type(EntryType::Directory);
            header.set_size(0);
            builder.append_data(&mut header, legal.join(module), io::empty()).unwrap();
        }
        let mut link = Header::new_gnu();
        link.set_entry_type(EntryType::Symlink);
        link.set_size(0);
        builder.append_link(&mut link, legal.join("java.xml/LICENSE"), target).unwrap();
        let mut file = Header::new_gnu();
        file.set_entry_type(EntryType::Regular);
        file.set_size(4);
        file.set_mode(0o644);
        builder.append_data(&mut file, legal.join("java.base/LICENSE"), &b"text"[..]).unwrap();
        builder.into_inner().unwrap()
    }

    #[test]
    fn correct_length_does_not_authorize_a_different_digest() {
        assert!(matches!(
            verify_download(DOWNLOAD_BYTES, Sha256::new()),
            Err(Failure::Step(PlatformSetupRunError::Failed { class: Class::Integrity, .. }))
        ));
    }

    #[test]
    fn entries_cannot_write_outside_the_pinned_directory() {
        for path in ["/private/file", "../file", "other/file", &format!("{DIRECTORY}/../file")] {
            assert!(checked_path(Path::new(path)).is_err(), "{path}");
        }
    }

    #[test]
    fn only_the_internal_jre_license_link_is_restored_even_if_it_precedes_its_target() {
        let stage = tempfile::tempdir().unwrap();
        let link = stage.path().join(DIRECTORY).join("work/jre/legal/java.xml/LICENSE");
        let cancel = CancellationToken::new();
        let unsafe_link = archive("../../../../../../outside");
        assert!(extract(unsafe_link.as_slice(), stage.path(), &cancel).is_err());
        assert!(!link.is_symlink());
        let release = archive("../java.base/LICENSE");
        extract(release.as_slice(), stage.path(), &cancel).unwrap();
        assert_eq!(fs::read_to_string(link).unwrap(), "text");
    }

    #[test]
    fn cancelled_extraction_writes_no_entries() {
        let stage = tempfile::tempdir().unwrap();
        let cancel = CancellationToken::new();
        cancel.cancel();
        let input = archive("../java.base/LICENSE");
        assert!(extract(input.as_slice(), stage.path(), &cancel).is_err());
        assert!(!stage.path().join(DIRECTORY).exists());
    }

    #[test]
    fn promotion_never_replaces_an_existing_release() {
        let root = tempfile::tempdir().unwrap();
        let stage = tempfile::tempdir_in(root.path()).unwrap();
        let installed = root.path().join(DIRECTORY);
        fs::create_dir(&installed).unwrap();
        fs::create_dir(stage.path().join(DIRECTORY)).unwrap();
        fs::write(stage.path().join(DIRECTORY).join("new"), b"new").unwrap();
        assert!(promote(stage.path(), root.path()).is_err());
        assert!(!installed.join("new").exists());
        fs::remove_dir(installed.as_path()).unwrap();
        promote(stage.path(), root.path()).unwrap();
        assert_eq!(fs::read(installed.join("new")).unwrap(), b"new");
    }
}
