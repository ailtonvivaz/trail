//! Reads an iOS artifact on the Mac. Read-only: nothing is unpacked to disk and nothing is signed
//! or changed.
//!
//! An `.app` folder is read in place, including the head of the executable (the simulator check by
//! Mach-O load command). An `.ipa` is a zip: `/usr/bin/unzip -p` streams the two small entries
//! (`Info.plist`, `embedded.mobileprovision`); the executable is not extracted (it can be hundreds
//! of MB), so the simulator check falls back to `CFBundleSupportedPlatforms`.

use std::fs;
use std::io::Read;
use std::path::Path;
use std::process::{Child, Command, Stdio};

use sha2::{Digest, Sha256};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::property_list::{parse_dictionary, string, strings};
use crate::provisioning_precheck::{ProvisioningArtifact, optional_file, read_executable_header};

static LOG: Logger = Logger::new(Area::Ios, "device-artifact");

/// Ceiling for what one `unzip` call may print. `Info.plist` and the profile are a few KB to a few
/// hundred KB; the entry listing of a large `.ipa` is a few MB. A hostile archive must not grow the
/// daemon without bound.
pub(crate) const MAXIMUM_ENTRY_BYTES: usize = 16 * 1024 * 1024;
pub(crate) const MAXIMUM_LISTING_BYTES: usize = 64 * 1024 * 1024;

/// `reason` values of the `invalid_argument` errors, the names the simulator and Android use for
/// the same failures.
mod reason {
    pub const UNSUPPORTED_ARTIFACT: &str = "unsupported_artifact";
    pub const UNREADABLE_ARCHIVE: &str = "unreadable_archive";
    pub const ARTIFACT_MISSING: &str = "artifact_missing";
}

/// What the host reads of an `.ipa` or `.app` before an install uploads a byte.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IosDeviceArtifactInfo {
    pub artifact: ProvisioningArtifact,
    pub bundle_identifier: Option<String>,
    /// SHA-256 of an `.ipa` file; `None` for an `.app` folder.
    pub sha256: Option<String>,
}

pub struct IosDeviceArtifactReader;

impl IosDeviceArtifactReader {
    /// Blocks on the file system and on `unzip`.
    pub fn read(path: &Path) -> TrailResult<IosDeviceArtifactInfo> {
        let Ok(metadata) = fs::metadata(path) else {
            return Err(invalid("The artifact does not exist.", reason::ARTIFACT_MISSING));
        };
        if metadata.is_dir() {
            return read_bundle(path);
        }
        if !has_extension(path, "ipa") {
            return Err(unsupported_artifact());
        }
        read_ipa(path)
    }
}

fn has_extension(path: &Path, expected: &str) -> bool {
    path.extension().is_some_and(|extension| extension.to_string_lossy().to_lowercase() == expected)
}

fn read_bundle(path: &Path) -> TrailResult<IosDeviceArtifactInfo> {
    if !has_extension(path, "app") {
        return Err(unsupported_artifact());
    }
    let plist = info_plist(optional_file(&path.join("Info.plist")))?;
    let profile_data = optional_file(&path.join("embedded.mobileprovision"));
    let executable_header = plist.executable.as_deref().and_then(|name| read_executable_header(path, name));
    Ok(IosDeviceArtifactInfo {
        artifact: ProvisioningArtifact {
            profile_data,
            executable_header,
            supported_platforms: plist.supported_platforms,
        },
        bundle_identifier: plist.bundle_identifier,
        sha256: None,
    })
}

fn read_ipa(path: &Path) -> TrailResult<IosDeviceArtifactInfo> {
    let archive = path.to_string_lossy();
    let names = listing(&archive, MAXIMUM_LISTING_BYTES)?;
    let names = String::from_utf8_lossy(&names);
    let entries: Vec<&str> = names.split(['\n', '\r']).filter(|entry| !entry.is_empty()).collect();
    let Some(app) = entries.iter().find_map(|entry| app_folder(entry)) else {
        return Err(invalid("The .ipa has no app in its Payload folder.", reason::UNSUPPORTED_ARTIFACT));
    };
    let plist = info_plist(Some(entry(&archive, &format!("{app}/Info.plist"), MAXIMUM_ENTRY_BYTES)?))?;
    let profile_entry = format!("{app}/embedded.mobileprovision");
    let mut profile_data = None;
    if entries.contains(&profile_entry.as_str()) {
        match entry(&archive, &profile_entry, MAXIMUM_ENTRY_BYTES) {
            Ok(data) => profile_data = Some(data),
            // The pre-check then reports the missing profile; the cause is kept for the log.
            Err(error) => LOG.debug("embedded profile not read", &[("error", LogValue::error(&error))]),
        }
    }
    Ok(IosDeviceArtifactInfo {
        artifact: ProvisioningArtifact {
            profile_data,
            executable_header: None,
            supported_platforms: plist.supported_platforms,
        },
        bundle_identifier: plist.bundle_identifier,
        sha256: Some(sha256(path)?),
    })
}

/// `Payload/Name.app` for an entry inside it, `None` for anything else.
fn app_folder(entry: &str) -> Option<String> {
    let mut parts = entry.split('/').filter(|part| !part.is_empty());
    let (payload, app) = (parts.next()?, parts.next()?);
    (payload == "Payload" && app.ends_with(".app")).then(|| format!("Payload/{app}"))
}

/// `unzip` reads member names as wildcard patterns (`*`, `?`, `[...]`); a name taken from the
/// archive listing must match exactly that member, so the pattern characters (and the escape) are
/// backslash-escaped.
pub(crate) fn member(name: &str) -> String {
    let mut escaped = String::with_capacity(name.len());
    for character in name.chars() {
        if "\\*?[]".contains(character) {
            escaped.push('\\');
        }
        escaped.push(character);
    }
    escaped
}

/// The names inside the zip at `archive`, one per line.
fn listing(archive: &str, maximum_bytes: usize) -> TrailResult<Vec<u8>> {
    let arguments = if cfg!(windows) { ["-tf", archive] } else { ["-Z1", archive] };
    unzip(&arguments, maximum_bytes)
}

/// What the entry `name` of the zip at `archive` holds.
pub(crate) fn entry(archive: &str, name: &str, maximum_bytes: usize) -> TrailResult<Vec<u8>> {
    let extraction = if cfg!(windows) { "-xOf" } else { "-p" };
    unzip(&[extraction, archive, &member(name)], maximum_bytes)
}

/// The system's reader of zips. Windows has no `unzip`; its `tar` reads them too, with the same
/// patterns.
#[cfg(not(windows))]
fn program() -> Command {
    Command::new("/usr/bin/unzip")
}

#[cfg(windows)]
fn program() -> Command {
    use std::os::windows::process::CommandExt;
    let mut command = Command::new(trail_ios_toolchain::tar_program());
    // No console window of its own.
    command.creation_flags(0x0800_0000);
    command
}

/// Runs the zip reader and returns its standard output, at most `maximum_bytes` of it: past that
/// the child is terminated and the archive is refused. Arguments are passed as an array (no shell).
fn unzip(arguments: &[&str], maximum_bytes: usize) -> TrailResult<Vec<u8>> {
    let mut child =
        program().args(arguments).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().map_err(
            |error| {
                LOG.debug("unzip could not run", &[("error", LogValue::error(&error))]);
                unreadable("The .ipa could not be read.")
            },
        )?;
    // Drain while the child runs (a full pipe would block it), counting against the ceiling.
    let mut data = Vec::new();
    let mut exceeded = false;
    let mut failure = None;
    if let Some(mut output) = child.stdout.take() {
        let mut chunk = vec![0u8; 64 * 1024];
        loop {
            match output.read(&mut chunk) {
                Ok(0) => break,
                Ok(count) => {
                    data.extend_from_slice(&chunk[..count]);
                    if data.len() > maximum_bytes {
                        exceeded = true;
                        break;
                    }
                }
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                Err(error) => {
                    failure = Some(error);
                    break;
                }
            }
        }
    }
    if exceeded || failure.is_some() {
        stop(&mut child);
    }
    let status = child.wait();
    if let Some(error) = failure {
        LOG.debug("unzip output not read", &[("error", LogValue::error(&error))]);
        return Err(unreadable("The .ipa could not be read."));
    }
    if exceeded {
        LOG.debug("unzip output exceeded the ceiling", &[("limit", LogValue::public(maximum_bytes))]);
        return Err(unreadable("The .ipa has an entry larger than the limit."));
    }
    match status {
        Ok(status) if status.success() => Ok(data),
        Ok(_) => Err(unreadable("The .ipa could not be read.")),
        Err(error) => {
            LOG.debug("unzip exit not read", &[("error", LogValue::error(&error))]);
            Err(unreadable("The .ipa could not be read."))
        }
    }
}

fn stop(child: &mut Child) {
    if let Err(error) = child.kill() {
        LOG.debug("unzip not stopped", &[("error", LogValue::error(&error))]);
    }
}

fn sha256(path: &Path) -> TrailResult<String> {
    let failed = |error: std::io::Error| {
        LOG.debug("artifact not hashed", &[("error", LogValue::error(&error))]);
        unreadable("The .ipa could not be read.")
    };
    let mut file = fs::File::open(path).map_err(failed)?;
    let mut hasher = Sha256::new();
    let mut chunk = vec![0u8; 1 << 20];
    loop {
        match file.read(&mut chunk) {
            Ok(0) => break,
            Ok(count) => hasher.update(&chunk[..count]),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(failed(error)),
        }
    }
    Ok(hasher.finalize().iter().map(|byte| format!("{byte:02x}")).collect())
}

struct InfoPlist {
    bundle_identifier: Option<String>,
    executable: Option<String>,
    supported_platforms: Vec<String>,
}

fn info_plist(data: Option<Vec<u8>>) -> TrailResult<InfoPlist> {
    let Some(object) = data.as_deref().and_then(parse_dictionary) else {
        return Err(unreadable("The artifact has no readable Info.plist."));
    };
    Ok(InfoPlist {
        bundle_identifier: string(&object, "CFBundleIdentifier"),
        executable: string(&object, "CFBundleExecutable"),
        supported_platforms: strings(&object, "CFBundleSupportedPlatforms"),
    })
}

fn unsupported_artifact() -> TrailError {
    invalid("An iOS artifact is an .ipa file or an .app folder.", reason::UNSUPPORTED_ARTIFACT)
}

fn unreadable(message: &str) -> TrailError {
    invalid(message, reason::UNREADABLE_ARCHIVE)
}

fn invalid(message: &str, reason: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("reason", reason)
}
