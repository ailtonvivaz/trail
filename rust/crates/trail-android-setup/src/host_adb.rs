//! The adb the host has outside the SDK being set up.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock, PoisonError};
use std::time::{Duration, SystemTime};

use trail_android::command::AndroidCommand;
use trail_android::tooling::{AdbInstallation, HostEnvironment, HostPlatform, HostTool, HostToolResolver};
use trail_base::OnDrop;
use trail_logging::{Area, LogValue, Logger};

use crate::commands::HostCommands;
use crate::detector::AndroidAdbPresence;

static LOG: Logger = Logger::new(Area::Android, "setup.provider");
static WATCHER_LOG: Logger = Logger::new(Area::Android, "setup.watcher");

const VERSION_TIMEOUT: Duration = Duration::from_secs(5);

/// The adb the resolver picks on this host (override/env → PATH → package managers → known SDK). One
/// in a real `platform-tools` folder counts as present; a loose one counts only when `adb version`
/// runs, checked once per binary (`health` remembers the answer until the file changes).
pub async fn host_adb_presence(
    environment: &HostEnvironment,
    commands: &dyn HostCommands,
    health: &AndroidLooseAdbHealth,
) -> AndroidAdbPresence {
    let tool = match HostToolResolver::<trail_android::tooling::LocalHostToolFileSystem>::default().resolve_tool(
        HostTool::Adb,
        None,
        environment,
    ) {
        Ok(tool) => tool,
        Err(error) => {
            LOG.debug("No adb on this host", &[("error", LogValue::error(&error))]);
            return AndroidAdbPresence::None;
        }
    };
    let path = tool.executable_path.to_string_lossy().into_owned();
    match AdbInstallation::inspect(&tool.executable_path) {
        AdbInstallation::Revisioned { revision, .. } => AndroidAdbPresence::Revisioned { path, revision },
        AdbInstallation::Loose => {
            if health.runs(&tool.executable_path, commands).await {
                AndroidAdbPresence::Loose { path }
            } else {
                AndroidAdbPresence::None
            }
        }
    }
}

/// The PATH folders, the package managers' bin folders and the real folder of the adb in use: where
/// an adb appears or disappears without touching the SDK.
pub fn host_adb_watch_folders(environment: &HostEnvironment) -> Vec<PathBuf> {
    let separator = match environment.platform {
        HostPlatform::Posix => ':',
        HostPlatform::Windows => ';',
    };
    let mut folders: Vec<PathBuf> =
        environment.value("PATH").unwrap_or_default().split(separator).map(PathBuf::from).collect();
    folders.extend(environment.package_manager_directories.iter().map(PathBuf::from));
    match HostToolResolver::<trail_android::tooling::LocalHostToolFileSystem>::default().resolve_tool(
        HostTool::Adb,
        None,
        environment,
    ) {
        Ok(adb) => {
            let real = trail_host::paths::canonicalize(&adb.executable_path)
                .inspect_err(|error| WATCHER_LOG.debug("adb path not resolved", &[("error", LogValue::error(error))]))
                .unwrap_or(adb.executable_path);
            folders.extend(real.parent().map(Path::to_path_buf));
        }
        Err(error) => WATCHER_LOG.debug("No adb to watch yet", &[("error", LogValue::error(&error))]),
    }
    let mut seen = HashSet::new();
    folders.into_iter().filter(|folder| folder.is_absolute() && seen.insert(folder.clone())).collect()
}

#[derive(Clone, PartialEq, Eq)]
struct Stamp {
    path: PathBuf,
    modified: Option<SystemTime>,
    size: Option<u64>,
}

/// Whether a loose adb runs (`adb version` exits 0 within 5 s), remembered per binary: the answer
/// holds until the file's modification date or size changes, so detection spawns adb once, not on
/// every pass.
#[derive(Default)]
pub struct AndroidLooseAdbHealth {
    remembered: Mutex<Option<(Stamp, bool)>>,
}

impl AndroidLooseAdbHealth {
    pub fn shared() -> &'static Self {
        static SHARED: OnceLock<AndroidLooseAdbHealth> = OnceLock::new();
        SHARED.get_or_init(Self::default)
    }

    pub async fn runs(&self, executable: &Path, commands: &dyn HostCommands) -> bool {
        let stamp = stamp(executable);
        let remembered = self.remembered.lock().unwrap_or_else(PoisonError::into_inner).clone();
        if let Some((known, runs)) = remembered
            && known == stamp
        {
            return runs;
        }
        // A cancelled check is dropped here and remembers nothing: it is no answer about the binary.
        let command = AndroidCommand::new(executable, ["version"]);
        let private_path = LogValue::private(executable.display());
        let cancelled = OnDrop::new(|| {
            LOG.debug("Loose adb check cancelled", &[("path", LogValue::private(executable.display()))]);
        });
        let answer = commands.execute(command, VERSION_TIMEOUT).await;
        cancelled.disarm();
        let runs = match answer {
            Ok(result) => {
                let runs = result.termination.succeeded();
                if !runs {
                    LOG.debug("Loose adb does not run; setup downloads platform-tools", &[("path", private_path)]);
                }
                runs
            }
            Err(error) => {
                LOG.debug(
                    "Loose adb failed; setup downloads platform-tools",
                    &[("path", private_path), ("error", LogValue::error(&error))],
                );
                false
            }
        };
        *self.remembered.lock().unwrap_or_else(PoisonError::into_inner) = Some((stamp, runs));
        runs
    }
}

fn stamp(executable: &Path) -> Stamp {
    let path = trail_host::paths::canonicalize(executable)
        .inspect_err(|error| LOG.debug("Loose adb path not resolved", &[("error", LogValue::error(error))]))
        .unwrap_or_else(|_| executable.to_path_buf());
    match std::fs::metadata(&path) {
        Ok(metadata) => Stamp { modified: metadata.modified().ok(), size: Some(metadata.len()), path },
        Err(error) => {
            LOG.debug(
                "Loose adb attributes unreadable",
                &[("path", LogValue::private(path.display())), ("error", LogValue::error(&error))],
            );
            Stamp { path, modified: None, size: None }
        }
    }
}
