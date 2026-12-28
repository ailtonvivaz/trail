//! The managed link that makes the Trail command available in a terminal (`~/.local/bin/<command>`).
//!
//! Only the file system and the values passed in are involved, so a temporary home tests every state.
//! Creating the link is always an explicit action; the only automatic change is re-pointing a link
//! whose target no longer exists (see [`TrailCommandLink::repair_once_per_process`]).

use std::collections::HashMap;
use std::fmt;
use std::io;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use trail_host::process::executable_name;
use trail_logging::{Area, LogValue, Logger};

use super::channel::resolve_links;
use super::{
    NativeInstallation, TrailInstallationChannel, TrailProduct, current_executable, host_links,
    resolve_command_executable,
};

static LOG: Logger = Logger::new(Area::Install, "command-link");

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrailCommandLinkState {
    Absent,
    PointsHere,
    /// A Trail link to another installation; `exists` says whether that installation is still there.
    PointsToAnotherTrail {
        target: String,
        exists: bool,
    },
    /// A regular file, a folder or a link to another program: Trail never touches it.
    NotTrails(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrailCommandLinkError {
    DevelopmentBuild,
    ExecutableUnknown,
    Translocated,
    AnotherTrail { target: String },
    NotTrails(String),
    ManagedByHomebrew,
    Failed(String),
}

impl fmt::Display for TrailCommandLinkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::DevelopmentBuild => write!(
                f,
                "A development build never touches the command link; set {} to use another folder.",
                TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY
            ),
            Self::ExecutableUnknown => f.write_str("This Trail's executable could not be located."),
            Self::Translocated => f.write_str(
                "Trail is running from a quarantined or disk-image location. Move Trail to Applications first, \
                 open it from there, then run this again.",
            ),
            Self::AnotherTrail { target } => {
                write!(f, "The command link points to another Trail ({target}). Use --replace to point it here.")
            }
            Self::NotTrails(what) => write!(
                f,
                "The command link location holds something that is not Trail's ({what}); Trail leaves it alone."
            ),
            Self::ManagedByHomebrew => {
                write!(f, "Homebrew links {} itself; run `trail cli status` to see it.", TrailProduct::COMMAND_NAME)
            }
            Self::Failed(reason) => write!(f, "The command link could not be changed: {reason}"),
        }
    }
}

impl std::error::Error for TrailCommandLinkError {}

#[derive(Debug, Clone)]
#[non_exhaustive]
pub struct TrailCommandLink {
    pub home: PathBuf,
    pub environment: HashMap<String, String>,
    pub development: bool,
    /// This installation's `trail` command, links resolved; `None` when it cannot be located.
    pub executable: Option<PathBuf>,
}

impl TrailCommandLink {
    /// Points the link folder somewhere else. A development build only works with it, so it never
    /// touches the user's real link.
    pub const DIRECTORY_ENVIRONMENT_KEY: &'static str = "TRAIL_COMMAND_LINK_DIR";

    pub fn new(
        home: impl Into<PathBuf>,
        environment: HashMap<String, String>,
        development: bool,
        executable: Option<&Path>,
    ) -> Self {
        Self { home: home.into(), environment, development, executable: executable.map(resolve_links) }
    }

    /// The link of the running process: its home, environment, build and `trail` command.
    pub fn current() -> Self {
        let environment: HashMap<String, String> = std::env::vars_os()
            .filter_map(|(key, value)| Some((key.into_string().ok()?, value.into_string().ok()?)))
            .collect();
        let home = trail_host::paths::user_home().unwrap_or_default();
        let executable = resolve_command_executable(current_executable().as_deref(), &host_links::is_executable);
        Self::new(home, environment, cfg!(debug_assertions), executable.as_deref())
    }

    pub(super) fn variable(&self, name: &str) -> Option<&str> {
        self.environment
            .get(name)
            .or_else(|| {
                if cfg!(windows) {
                    self.environment.iter().find(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, value)| value)
                } else {
                    None
                }
            })
            .map(String::as_str)
            .filter(|value| !value.is_empty())
    }

    /// The per-user installer is independent of the daemon's data directory. A build with
    /// an isolated command link must not modify the person's real installation.
    pub fn native_root(&self) -> Option<PathBuf> {
        if self.development || self.variable(Self::DIRECTORY_ENVIRONMENT_KEY).is_some() {
            return None;
        }
        if cfg!(windows) {
            let local = PathBuf::from(self.variable("LOCALAPPDATA")?);
            return local.is_absolute().then(|| local.join("Programs").join("Trail"));
        }
        (cfg!(target_os = "linux") && self.home.is_absolute()).then(|| self.home.join(".local/lib/trail"))
    }

    /// The Windows installer exposes a regular launcher on PATH, without requiring permission
    /// to create symlinks. Never unlink that file from a command that manages symbolic links.
    fn native_launcher_path(&self) -> Option<PathBuf> {
        if !cfg!(windows) {
            return None;
        }
        Some(self.native_root()?.join(executable_name(TrailProduct::COMMAND_NAME)))
    }

    /// The terminal entry's path, or `None` for a development build without an override.
    pub fn location(&self) -> Option<PathBuf> {
        if let Some(launcher) = self.native_launcher_path()
            && launcher.with_file_name("installation.json").is_file()
        {
            return Some(launcher);
        }
        let directory = match self.variable(Self::DIRECTORY_ENVIRONMENT_KEY) {
            Some(directory) => PathBuf::from(directory),
            None if self.development => return None,
            None => self.home.join(".local").join("bin"),
        };
        Some(standardized(&directory.join(executable_name(TrailProduct::COMMAND_NAME))))
    }

    /// Whether the link's folder is one of the `PATH` entries.
    pub fn directory_is_on_path(&self) -> bool {
        let Some(location) = self.location() else { return false };
        let Some(directory) = location.parent() else { return false };
        self.path_entries().iter().any(|entry| {
            let candidate = standardized(entry);
            candidate == directory
                || (cfg!(windows) && candidate.as_os_str().eq_ignore_ascii_case(directory.as_os_str()))
        })
    }

    /// The line to put in a shell profile (Trail never edits it) so the link's folder is on `PATH`
    /// (`$HOME` kept as a variable when the folder is inside the home); `None` without a link location.
    /// On Windows the profile is PowerShell's.
    pub fn path_hint(&self) -> Option<String> {
        let location = self.location()?;
        let folder = location.parent()?;
        let shown = match folder.strip_prefix(standardized(&self.home)) {
            Ok(rest) if rest.as_os_str().is_empty() => "$HOME".to_owned(),
            Ok(rest) => format!("$HOME{}{}", std::path::MAIN_SEPARATOR, rest.to_string_lossy()),
            Err(_) => folder.to_string_lossy().into_owned(),
        };
        Some(if cfg!(windows) {
            format!("$env:Path = \"{shown};$env:Path\"")
        } else {
            format!("export PATH=\"{shown}:$PATH\"")
        })
    }

    /// The first executable the Trail command name resolves to on `PATH`.
    pub fn first_on_path(&self) -> Option<PathBuf> {
        self.path_entries()
            .into_iter()
            .map(|entry| entry.join(executable_name(TrailProduct::COMMAND_NAME)))
            .find(|candidate| host_links::is_executable(candidate))
    }

    pub(super) fn path_entries(&self) -> Vec<PathBuf> {
        let path = self.variable("PATH").unwrap_or_default();
        std::env::split_paths(path).filter(|entry| !entry.as_os_str().is_empty()).collect()
    }

    /// A GUI app may not have the shell's PATH. In particular, the Homebrew cask can
    /// expose the app's command through its own link even when the app is in Applications.
    pub(super) fn homebrew_commands(&self) -> Vec<PathBuf> {
        let mut commands = Vec::new();
        if cfg!(target_os = "macos") && self.variable(Self::DIRECTORY_ENVIRONMENT_KEY).is_none() {
            commands.extend([PathBuf::from("/opt/homebrew/bin/trail"), PathBuf::from("/usr/local/bin/trail")]);
        }
        if cfg!(unix)
            && let Some(prefix) = self.variable("HOMEBREW_PREFIX").map(Path::new).filter(|path| path.is_absolute())
        {
            commands.push(prefix.join("bin/trail"));
        }
        commands
    }

    pub(super) fn has_other_command(&self) -> bool {
        self.first_on_path().is_some()
            || self.homebrew_commands().iter().any(|command| host_links::is_executable(command))
    }

    /// Where the link points, as the link itself says (standardized, not followed further), whether or
    /// not that file exists; `None` when there is no link there or it is not a symbolic link.
    pub fn link_target(&self) -> Option<PathBuf> {
        let location = self.location()?;
        if self.native_launcher_path().as_ref() == Some(&location) {
            return NativeInstallation::for_executable(&location).map(|installation| installation.command());
        }
        match destination(&location) {
            Ok(target) => Some(target),
            Err(error) => {
                // No link there, or a file that is not one: both are "no target".
                LOG.debug(
                    "Command link has no readable target",
                    &[("path", LogValue::private(location.display())), ("reason", LogValue::private(&error))],
                );
                None
            }
        }
    }

    pub fn state(&self) -> TrailCommandLinkState {
        let Some(location) = self.location() else { return TrailCommandLinkState::Absent };
        self.state_at(&location)
    }

    fn state_at(&self, location: &Path) -> TrailCommandLinkState {
        if self.native_launcher_path().as_deref() == Some(location) {
            let Some(installation) = NativeInstallation::for_executable(location) else {
                return TrailCommandLinkState::NotTrails("an inactive or incomplete Trail installation".to_owned());
            };
            if self
                .executable
                .as_ref()
                .is_some_and(|path| *path == installation.command() || *path == installation.launcher())
            {
                return TrailCommandLinkState::PointsHere;
            }
            return TrailCommandLinkState::PointsToAnotherTrail {
                target: location.to_string_lossy().into_owned(),
                exists: true,
            };
        }
        // Does not follow a final link.
        let metadata = match std::fs::symlink_metadata(location) {
            Ok(metadata) => metadata,
            Err(error) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => {
                return TrailCommandLinkState::Absent;
            }
            Err(error) => {
                LOG.debug(
                    "Command link could not be inspected",
                    &[("path", LogValue::private(location.display())), ("reason", LogValue::private(&error))],
                );
                return TrailCommandLinkState::NotTrails(format!("unreadable: {error}"));
            }
        };
        if !metadata.is_symlink() {
            let what = if metadata.is_dir() { "a folder" } else { "a regular file" };
            return TrailCommandLinkState::NotTrails(what.to_owned());
        }
        let target = match destination(location) {
            Ok(target) => target,
            Err(error) => {
                LOG.debug(
                    "Command link destination unreadable",
                    &[("path", LogValue::private(location.display())), ("reason", LogValue::private(&error))],
                );
                return TrailCommandLinkState::NotTrails("an unreadable link".to_owned());
            }
        };
        let exists = target.exists();
        if exists && self.executable.as_ref().is_some_and(|executable| resolve_links(&target) == *executable) {
            return TrailCommandLinkState::PointsHere;
        }
        let shown = target.to_string_lossy().into_owned();
        if !Self::is_trail_command(&target, exists) {
            return TrailCommandLinkState::NotTrails(format!("a link to {shown}"));
        }
        TrailCommandLinkState::PointsToAnotherTrail { target: shown, exists }
    }

    /// Whether `target` is another Trail's command, on positive evidence: named like the command and
    /// inside a Homebrew install of Trail or in an app bundle whose name starts with Trail, or a live
    /// file with Trail's `traild` beside it. Another program that happens to be called `trail` is not
    /// Trail's: never repaired, replaced or removed.
    pub fn is_trail_command(target: &Path, exists: bool) -> bool {
        let resolved = resolve_links(target);
        let command = executable_name(TrailProduct::COMMAND_NAME);
        if ![target, resolved.as_path()].iter().any(|path| path.file_name().is_some_and(|name| *name == *command)) {
            return false;
        }
        if TrailInstallationChannel::detect(Some(target)) == TrailInstallationChannel::Homebrew {
            return true;
        }
        if let Some(bundle) = TrailInstallationChannel::app_bundle(Some(target))
            && bundle.file_name().is_some_and(|name| name.to_string_lossy().to_lowercase().starts_with("trail"))
        {
            return true;
        }
        exists
            && (NativeInstallation::for_executable(&resolved).is_some()
                || resolved.parent().is_some_and(|directory| {
                    host_links::is_executable(&directory.join(executable_name(TrailProduct::DAEMON_NAME)))
                }))
    }

    /// Links this installation as the command. Refuses a translocated app, a link to a live other Trail
    /// unless `replacing_another_trail`, and anything that is not Trail's.
    pub fn install(&self, replacing_another_trail: bool) -> Result<TrailCommandLinkState, TrailCommandLinkError> {
        let location = self.location().ok_or(TrailCommandLinkError::DevelopmentBuild)?;
        if self.native_launcher_path().as_ref() == Some(&location) {
            if self.state_at(&location) == TrailCommandLinkState::PointsHere && self.directory_is_on_path() {
                return Ok(TrailCommandLinkState::PointsHere);
            }
            return Err(TrailCommandLinkError::Failed(
                "Run the PowerShell installer to configure the Trail command.".into(),
            ));
        }
        let executable = self.executable.as_deref().ok_or(TrailCommandLinkError::ExecutableUnknown)?;
        if Self::is_translocated(executable) {
            return Err(TrailCommandLinkError::Translocated);
        }
        match self.state_at(&location) {
            TrailCommandLinkState::Absent | TrailCommandLinkState::PointsToAnotherTrail { exists: false, .. } => {}
            TrailCommandLinkState::PointsHere => return Ok(TrailCommandLinkState::PointsHere),
            TrailCommandLinkState::PointsToAnotherTrail { target, exists: true } => {
                if !replacing_another_trail {
                    return Err(TrailCommandLinkError::AnotherTrail { target });
                }
            }
            TrailCommandLinkState::NotTrails(what) => return Err(TrailCommandLinkError::NotTrails(what)),
        }
        let stable = NativeInstallation::for_executable(executable).map(|installation| installation.launcher());
        replace_atomically(&location, stable.as_deref().unwrap_or(executable))?;
        LOG.debug(
            "Command link installed",
            &[("path", LogValue::private(location.display())), ("target", LogValue::private(executable.display()))],
        );
        Ok(self.state())
    }

    /// Removes a link that points here or is broken; leaves a live link to another Trail and anything
    /// not Trail's alone.
    pub fn remove(&self) -> Result<TrailCommandLinkState, TrailCommandLinkError> {
        let location = self.location().ok_or(TrailCommandLinkError::DevelopmentBuild)?;
        if self.native_launcher_path().as_ref() == Some(&location) {
            return Err(TrailCommandLinkError::Failed(
                "The PowerShell installer manages this command. Remove its PATH entry to hide it from the terminal."
                    .into(),
            ));
        }
        match self.state_at(&location) {
            TrailCommandLinkState::Absent => Ok(TrailCommandLinkState::Absent),
            TrailCommandLinkState::PointsHere | TrailCommandLinkState::PointsToAnotherTrail { exists: false, .. } => {
                std::fs::remove_file(&location).map_err(|error| TrailCommandLinkError::Failed(error.to_string()))?;
                LOG.debug("Command link removed", &[("path", LogValue::private(location.display()))]);
                Ok(TrailCommandLinkState::Absent)
            }
            TrailCommandLinkState::PointsToAnotherTrail { target, exists: true } => {
                Err(TrailCommandLinkError::AnotherTrail { target })
            }
            TrailCommandLinkState::NotTrails(what) => Err(TrailCommandLinkError::NotTrails(what)),
        }
    }

    /// A broken Trail link is re-pointed here; an absent link is not recreated and nothing else is
    /// touched. Returns whether the link was changed.
    pub fn repair_if_broken(&self) -> bool {
        if self.development && self.variable(Self::DIRECTORY_ENVIRONMENT_KEY).is_none() {
            return false;
        }
        // Homebrew links the command itself: a link into a versioned Cellar breaks again on the next
        // upgrade (the same refusal as `perform`).
        if TrailInstallationChannel::detect(self.executable.as_deref()) == TrailInstallationChannel::Homebrew {
            return false;
        }
        let TrailCommandLinkState::PointsToAnotherTrail { target, exists: false } = self.state() else {
            return false;
        };
        if self.has_other_command() {
            return false;
        }
        match self.install(false) {
            Ok(_) => {
                LOG.debug("Broken command link repaired", &[("target", LogValue::private(&target))]);
                true
            }
            Err(error) => {
                LOG.debug(
                    "Broken command link could not be repaired",
                    &[("target", LogValue::private(&target)), ("reason", LogValue::private(&error))],
                );
                false
            }
        }
    }

    /// What a release client calls when it starts: tries `repair_if_broken` once per process. `link`
    /// is only built the first time.
    pub fn repair_once_per_process(link: impl FnOnce() -> Self) {
        static REPAIRED: AtomicBool = AtomicBool::new(false);
        if !REPAIRED.swap(true, Ordering::SeqCst) {
            link().repair_if_broken();
        }
    }

    /// Read the installation's own metadata without executing a program found on PATH.
    pub fn version_of_target(target: &Path) -> Option<String> {
        let resolved = resolve_links(target);
        if let Some(installation) = NativeInstallation::for_executable(&resolved) {
            return Some(installation.receipt.version);
        }
        if let Some(version) = TrailInstallationChannel::homebrew_version(&resolved) {
            return Some(version);
        }
        let directory = resolved.parent()?;
        let contents = directory.parent()?;
        if !(directory.file_name().is_some_and(|name| name == "MacOS")
            && contents.file_name().is_some_and(|name| name == "Contents"))
        {
            return None;
        }
        let path = contents.join("Info.plist");
        if !std::fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.is_file() && metadata.len() <= 1024 * 1024) {
            return None;
        }
        match plist::Value::from_file(&path) {
            Ok(info) => info
                .as_dictionary()?
                .get("CFBundleShortVersionString")?
                .as_string()
                .filter(|value| value.len() <= 64 && !value.chars().any(char::is_control))
                .map(str::to_owned),
            Err(error) => {
                // A removed or damaged bundle: the version is unknown, the link is still reported.
                LOG.debug(
                    "Command link target version unreadable",
                    &[("path", LogValue::private(path.display())), ("reason", LogValue::private(&error))],
                );
                None
            }
        }
    }

    /// Run from a quarantined copy (App Translocation) or straight from a mounted disk image: a link
    /// there dangles once the copy goes away or the image is ejected.
    pub fn is_translocated(executable: &Path) -> bool {
        executable.to_string_lossy().contains("/AppTranslocation/")
            || standardized(executable).to_string_lossy().starts_with("/Volumes/")
    }
}

/// `path` made absolute with `.` and `..` folded, without following links.
fn standardized(path: &Path) -> PathBuf {
    let absolute = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
    let mut result = PathBuf::new();
    for component in absolute.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                result.pop();
            }
            other => result.push(other),
        }
    }
    result
}

/// What the link at `location` says it points at, resolved against its folder.
fn destination(location: &Path) -> io::Result<PathBuf> {
    let destination = std::fs::read_link(location)?;
    let folder = location.parent().unwrap_or(location);
    Ok(standardized(&folder.join(destination)))
}

/// A temporary link in the same folder, then a rename over the final name: a reader sees the old link
/// or the new one, never none.
fn replace_atomically(location: &Path, executable: &Path) -> Result<(), TrailCommandLinkError> {
    let failed = |error: io::Error| TrailCommandLinkError::Failed(error.to_string());
    let directory = location.parent().unwrap_or(location);
    let name = location.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
    let temporary = directory.join(format!(".{name}.{}", uuid::Uuid::new_v4()));
    let result = std::fs::create_dir_all(directory)
        .and_then(|()| host_links::symlink_file(executable, &temporary))
        .and_then(|()| std::fs::rename(&temporary, location))
        .map_err(failed);
    if result.is_err()
        && let Err(error) = std::fs::remove_file(&temporary)
    {
        LOG.debug(
            "Temporary command link left behind",
            &[("path", LogValue::private(temporary.display())), ("reason", LogValue::private(&error))],
        );
    }
    result
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    #[test]
    fn the_path_hint_is_a_powershell_line() {
        let home = Path::new(r"C:\Users\dev");
        let link = TrailCommandLink::new(home, HashMap::new(), false, None);
        assert_eq!(link.path_hint().as_deref(), Some(r#"$env:Path = "$HOME\.local\bin;$env:Path""#));
        let folder = HashMap::from([(TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY.to_owned(), r"C:\links".to_owned())]);
        let elsewhere = TrailCommandLink::new(home, folder, true, None);
        assert_eq!(elsewhere.path_hint().as_deref(), Some(r#"$env:Path = "C:\links;$env:Path""#));
    }
}
