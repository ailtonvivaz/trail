//! One user installation. The receipt selects a generation, never an executable path.
//! Linux switches a single link to a complete directory. Windows replaces the receipt;
//! its launcher and the PATH entry stay outside the directory that is being updated.

use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};

use serde::Deserialize;
use trail_host::paths::canonicalize;
use trail_host::process::{executable_name, is_executable_file};
use trail_logging::{Area, LogValue, Logger};

use super::{TrailProduct, TrailProductVersion};

static LOG: Logger = Logger::new(Area::Install, "native-installation");
const RECEIPT: &str = "installation.json";
const MAX_RECEIPT_BYTES: u64 = 16 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NativeReceipt {
    pub schema_version: u32,
    pub source: String,
    pub version: String,
    pub active: String,
    pub archive_sha256: String,
    pub cli_requested: bool,
    pub desktop_requested: bool,
    pub path_added: bool,
    pub previous: Option<String>,
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn lower_hex(value: &str, length: usize) -> bool {
    value.len() == length && value.bytes().all(|byte| byte.is_ascii_digit() || matches!(byte, b'a'..=b'f'))
}

impl NativeReceipt {
    fn read(path: &Path) -> io::Result<Self> {
        let metadata = fs::symlink_metadata(path)?;
        if !metadata.is_file() || metadata.len() > MAX_RECEIPT_BYTES {
            return Err(invalid("The Trail installation record is not a regular file of the expected size."));
        }
        let mut bytes = Vec::new();
        fs::File::open(path)?.take(MAX_RECEIPT_BYTES + 1).read_to_end(&mut bytes)?;
        let receipt: Self = serde_json::from_slice(&bytes)?;
        if bytes.len() as u64 > MAX_RECEIPT_BYTES
            || receipt.schema_version != 1
            || receipt.source != "native"
            || !lower_hex(&receipt.active, 32)
            || !lower_hex(&receipt.archive_sha256, 64)
            || receipt.previous.as_ref().is_some_and(|id| !lower_hex(id, 32) || id == &receipt.active)
            || TrailProductVersion::new(&receipt.version).components().is_none()
        {
            return Err(invalid("The Trail installation record is invalid or requires a newer installer."));
        }
        Ok(receipt)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NativeInstallation {
    pub root: PathBuf,
    pub receipt: NativeReceipt,
}

impl NativeInstallation {
    /// Reads the selection once. A concurrent update can select another generation without
    /// redirecting an invocation that already chose this one.
    pub fn at(root: &Path) -> io::Result<Self> {
        Self::installed_at(root)?.ok_or_else(|| invalid("No Trail components are installed."))
    }

    /// An intentionally inactive installation still owns its launcher. Diagnostics should
    /// neither suggest a repair nor treat a retained generation as a current installation.
    pub(super) fn installed_at(root: &Path) -> io::Result<Option<Self>> {
        let root = canonicalize(root)?;
        let versions = root.join("versions");
        if !fs::symlink_metadata(&versions)?.is_dir() || canonicalize(&versions)? != versions {
            return Err(invalid("The Trail versions directory points outside the installation."));
        }

        #[cfg(windows)]
        let receipt = {
            let path = root.join(RECEIPT);
            if canonicalize(&path)? != path {
                return Err(invalid("The Trail installation record is redirected."));
            }
            NativeReceipt::read(&path)?
        };
        #[cfg(not(windows))]
        let receipt = {
            let selected = fs::read_link(root.join("current"))?;
            if selected.parent() != Some(Path::new("versions"))
                || !selected.file_name().and_then(|name| name.to_str()).is_some_and(|name| lower_hex(name, 32))
                || fs::read_link(root.join(RECEIPT))? != Path::new("current/installation.json")
                || fs::read_link(root.join(TrailProduct::COMMAND_NAME))? != Path::new("current/trail")
            {
                return Err(invalid("The Trail installation links do not select a version in this installation."));
            }
            let current = root.join(selected);
            if canonicalize(&current)? != current {
                return Err(invalid("The current Trail directory is redirected."));
            }
            let receipt = NativeReceipt::read(&current.join(RECEIPT))?;
            if current != versions.join(&receipt.active) {
                return Err(invalid("The Trail installation record names a different version directory."));
            }
            receipt
        };

        if !receipt.cli_requested && !receipt.desktop_requested {
            return Ok(None);
        }
        let installation = Self { root, receipt };
        let payload = versions.join(&installation.receipt.active);
        let command = installation.command();
        let daemon = payload.join(executable_name(TrailProduct::DAEMON_NAME));
        if canonicalize(&payload)? != payload
            || canonicalize(&command)? != command
            || canonicalize(&daemon)? != daemon
            || !is_executable_file(&command)
            || !is_executable_file(&daemon)
        {
            return Err(invalid("The selected Trail package is incomplete or redirected."));
        }
        #[cfg(windows)]
        {
            let launcher = installation.launcher();
            if !is_executable_file(&launcher) || canonicalize(&launcher)? != launcher {
                return Err(invalid("The Trail launcher does not match this installation."));
            }
        }
        Ok(Some(installation))
    }

    /// Recognizes only the active generation or its persistent entry point. A manually
    /// extracted package has no installation record, even when it contains the same binaries.
    pub fn for_executable(executable: &Path) -> Option<Self> {
        let executable = super::channel::resolve_links(executable);
        let command = executable_name(TrailProduct::COMMAND_NAME);
        if executable.file_name()? != command.as_str() {
            return None;
        }
        let directory = executable.parent()?;
        let root = if directory.parent().and_then(Path::file_name).is_some_and(|name| name == "versions")
            && directory.file_name()?.to_str().is_some_and(|name| lower_hex(name, 32))
        {
            directory.parent()?.parent()?
        } else if directory.join(RECEIPT).is_file() {
            directory
        } else {
            return None;
        };
        let installation = match Self::at(root) {
            Ok(installation) => installation,
            Err(error) => {
                LOG.debug(
                    "Cannot verify a native Trail installation",
                    &[("root", LogValue::private(root.display())), ("error", LogValue::error(&error))],
                );
                return None;
            }
        };
        (executable == installation.command() || executable == installation.launcher()).then_some(installation)
    }

    pub fn launcher(&self) -> PathBuf {
        self.root.join(executable_name(TrailProduct::COMMAND_NAME))
    }

    pub fn command(&self) -> PathBuf {
        self.root.join("versions").join(&self.receipt.active).join(executable_name(TrailProduct::COMMAND_NAME))
    }
}
