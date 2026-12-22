//! Where the Android SDK and its executables are on this host.
//!
//! Paths are joined with the separator of the [`HostPlatform`] being resolved, not of the machine
//! running the code, so every platform's layout is resolved (and tested) the same way.

use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};

use crate::log::{DEVICE as LOG, error_field};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HostPlatform {
    Posix,
    Windows,
}

impl HostPlatform {
    pub fn current() -> Self {
        if cfg!(windows) { Self::Windows } else { Self::Posix }
    }

    fn path_list_separator(self) -> char {
        match self {
            Self::Posix => ':',
            Self::Windows => ';',
        }
    }

    fn directory_separator(self) -> char {
        match self {
            Self::Posix => '/',
            Self::Windows => '\\',
        }
    }

    fn join(self, root: &str, components: &[&str]) -> String {
        let separator = self.directory_separator();
        let mut result = root.trim_end_matches(separator).to_owned();
        for component in components {
            result.push(separator);
            result.push_str(component);
        }
        result
    }
}

pub const DEFAULT_PACKAGE_MANAGER_DIRECTORIES: [&str; 2] = ["/opt/homebrew/bin", "/usr/local/bin"];

/// The environment the SDK is looked up in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostEnvironment {
    pub variables: BTreeMap<String, String>,
    pub platform: HostPlatform,
    /// Package managers' bin folders searched for adb after the PATH (macOS/Linux only).
    pub package_manager_directories: Vec<String>,
}

impl HostEnvironment {
    pub fn new<K: Into<String>, V: Into<String>>(
        variables: impl IntoIterator<Item = (K, V)>,
        platform: HostPlatform,
    ) -> Self {
        Self {
            variables: variables.into_iter().map(|(key, value)| (key.into(), value.into())).collect(),
            platform,
            package_manager_directories: DEFAULT_PACKAGE_MANAGER_DIRECTORIES.map(str::to_owned).to_vec(),
        }
    }

    /// The environment of this process.
    pub fn process() -> Self {
        let variables = std::env::vars_os()
            .map(|(key, value)| (key.to_string_lossy().into_owned(), value.to_string_lossy().into_owned()));
        Self::new(variables, HostPlatform::current())
    }

    /// The value of `name`; Windows environment names ignore case.
    pub fn value(&self, name: &str) -> Option<&str> {
        if let Some(value) = self.variables.get(name) {
            return Some(value);
        }
        if self.platform != HostPlatform::Windows {
            return None;
        }
        self.variables.iter().find(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, value)| value.as_str())
    }

    fn non_empty(&self, name: &str) -> Option<&str> {
        self.value(name).filter(|value| !value.is_empty())
    }

    /// Android Studio's default SDK roots for this host: macOS `~/Library/Android/sdk`, Linux
    /// `~/Android/Sdk` (both POSIX, tried in that order), Windows `%LOCALAPPDATA%\Android\Sdk`.
    pub fn known_sdk_roots(&self) -> Vec<String> {
        match self.platform {
            HostPlatform::Posix => self.non_empty("HOME").map_or_else(Vec::new, |home| {
                let base = home.strip_suffix('/').unwrap_or(home);
                vec![format!("{base}/Library/Android/sdk"), format!("{base}/Android/Sdk")]
            }),
            HostPlatform::Windows => self.non_empty("LOCALAPPDATA").map_or_else(Vec::new, |local| {
                let base = local.strip_suffix('\\').unwrap_or(local);
                vec![format!("{base}\\Android\\Sdk")]
            }),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HostToolOverrides {
    pub adb_path: Option<PathBuf>,
    pub emulator_path: Option<PathBuf>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HostTool {
    Adb,
    Emulator,
}

impl HostTool {
    pub fn name(self) -> &'static str {
        match self {
            Self::Adb => "adb",
            Self::Emulator => "emulator",
        }
    }

    fn executable_name(self, platform: HostPlatform) -> String {
        if platform == HostPlatform::current() {
            trail_host::process::executable_name(self.name())
        } else if platform == HostPlatform::Windows {
            format!("{}.exe", self.name())
        } else {
            self.name().to_owned()
        }
    }

    fn sdk_directory(self) -> &'static str {
        match self {
            Self::Adb => "platform-tools",
            Self::Emulator => "emulator",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HostToolSource {
    ExplicitOverride,
    AndroidHome,
    AndroidSdkRoot,
    Path(usize),
    /// A package manager's bin folder when the PATH did not list it: an app opened from the Dock
    /// inherits launchd's minimal PATH, so this is how it sees Homebrew's adb.
    PackageManager(usize),
    /// Android Studio's default SDK location, tried last. An app opened from the Dock inherits
    /// launchd's environment (no ANDROID_HOME, minimal PATH), so this is how it finds the SDK.
    KnownLocation,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchAttempt {
    pub path: PathBuf,
    pub source: HostToolSource,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedHostTool {
    pub tool: HostTool,
    pub executable_path: PathBuf,
    pub source: HostToolSource,
    pub search_attempts: Vec<SearchAttempt>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostToolResolution {
    pub adb: ResolvedHostTool,
    pub emulator: ResolvedHostTool,
}

impl HostToolResolution {
    /// The SDK the resolved tools belong to: the folder above `emulator/emulator`, else above
    /// `platform-tools/adb`, else the emulator's own folder.
    pub fn sdk_root_path(&self) -> PathBuf {
        let parent = |path: &Path| path.parent().map(Path::to_path_buf).unwrap_or_default();
        let emulator = parent(&self.emulator.executable_path);
        if emulator.file_name().is_some_and(|name| name == "emulator") {
            return parent(&emulator);
        }
        let adb = parent(&self.adb.executable_path);
        if adb.file_name().is_some_and(|name| name == "platform-tools") {
            return parent(&adb);
        }
        emulator
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResolutionErrorKind {
    ExplicitOverrideUnavailable,
    ToolNotFound,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error(
    "{message} Searched: {}",
    search_attempts.iter().map(|attempt| attempt.path.display().to_string()).collect::<Vec<_>>().join(", ")
)]
pub struct HostToolResolutionError {
    pub kind: ResolutionErrorKind,
    pub tool: HostTool,
    pub message: String,
    pub search_attempts: Vec<SearchAttempt>,
}

impl HostToolResolutionError {
    pub fn code(&self) -> &'static str {
        match self.kind {
            ResolutionErrorKind::ExplicitOverrideUnavailable => "android_host_tool_override_unavailable",
            ResolutionErrorKind::ToolNotFound => "android_host_tool_not_found",
        }
    }

    /// Evidence that no Android SDK exists on the host (optional platform), as opposed to an SDK
    /// that is configured but broken: no explicit override, the tool was not found through any
    /// search location, and neither ANDROID_HOME, ANDROID_SDK_ROOT nor a known SDK location names
    /// an existing directory. adb alone on the PATH (Homebrew's `android-platform-tools`, for
    /// physical devices) is no emulator SDK; a missing emulator inside an existing SDK root is a
    /// partial (broken) SDK.
    pub fn indicates_absent_sdk(
        &self,
        environment: &HostEnvironment,
        directory_exists: impl Fn(&str) -> bool,
    ) -> bool {
        if self.kind != ResolutionErrorKind::ToolNotFound {
            return false;
        }
        let configured = ["ANDROID_HOME", "ANDROID_SDK_ROOT"].into_iter().filter_map(|name| environment.non_empty(name));
        configured.map(str::to_owned).chain(environment.known_sdk_roots()).all(|root| !directory_exists(&root))
    }
}

/// Where an adb binary lives. Revisioned: in a real SDK `platform-tools` folder (Android Studio's
/// SDK, Homebrew's `android-platform-tools` cask, Google's zip). Such a folder has a
/// `source.properties` with a `Pkg.Revision`; Google's own file may omit `Pkg.Path`, and then the
/// folder must be named `platform-tools`. Loose: a community build or a manual copy, with no
/// folder and no revision.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AdbInstallation {
    Revisioned { folder: PathBuf, revision: String },
    Loose,
}

impl AdbInstallation {
    pub fn revision(&self) -> Option<&str> {
        match self {
            Self::Revisioned { revision, .. } => Some(revision),
            Self::Loose => None,
        }
    }

    /// Follows symlinks (Homebrew's `bin/adb` points into the Caskroom) and reads the folder next
    /// to the real binary. A broken symlink or an unreadable folder is loose.
    pub fn inspect(executable_path: &Path) -> Self {
        let read = std::fs::canonicalize(executable_path).and_then(|resolved| {
            let folder = resolved.parent().map(Path::to_path_buf).unwrap_or_default();
            std::fs::read_to_string(folder.join("source.properties")).map(|text| (folder, text))
        });
        let (folder, text) = match read {
            Ok(read) => read,
            Err(error) => {
                LOG.debug("no source.properties next to adb; treating it as loose", &[error_field(&error)]);
                return Self::Loose;
            }
        };
        let values: BTreeMap<&str, &str> = text
            .lines()
            .filter_map(|line| line.split_once('='))
            .map(|(key, value)| (key.trim(), value.trim()))
            .collect();
        let package = values
            .get("Pkg.Path")
            .copied()
            .or_else(|| folder.file_name().and_then(|name| name.to_str()));
        match values.get("Pkg.Revision") {
            Some(revision) if package == Some("platform-tools") && !revision.is_empty() => {
                let revision = (*revision).to_owned();
                Self::Revisioned { folder, revision }
            }
            _ => Self::Loose,
        }
    }
}

pub trait HostToolFileSystem: Send + Sync {
    fn is_executable_file(&self, path: &Path, platform: HostPlatform) -> bool;

    /// Whether the adb at `path` lives in a real `platform-tools` folder.
    fn adb_installation(&self, _path: &Path) -> AdbInstallation {
        AdbInstallation::Loose
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct LocalHostToolFileSystem;

impl HostToolFileSystem for LocalHostToolFileSystem {
    fn is_executable_file(&self, path: &Path, platform: HostPlatform) -> bool {
        let Ok(metadata) = std::fs::metadata(path) else { return false };
        if metadata.is_dir() {
            return false;
        }
        match platform {
            HostPlatform::Posix => has_executable_bit(&metadata),
            // Windows has no executable bit. The resolver selects the `.exe` suffix, so an
            // existing non-directory is runnable.
            HostPlatform::Windows => true,
        }
    }

    fn adb_installation(&self, path: &Path) -> AdbInstallation {
        AdbInstallation::inspect(path)
    }
}

#[cfg(unix)]
fn has_executable_bit(metadata: &std::fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    metadata.permissions().mode() & 0o111 != 0
}

#[cfg(not(unix))]
fn has_executable_bit(_metadata: &std::fs::Metadata) -> bool {
    true
}

#[derive(Debug, Clone, Default)]
pub struct HostToolResolver<F = LocalHostToolFileSystem> {
    file_system: F,
}

impl<F: HostToolFileSystem> HostToolResolver<F> {
    pub fn new(file_system: F) -> Self {
        Self { file_system }
    }

    pub fn resolve(
        &self,
        overrides: &HostToolOverrides,
        environment: &HostEnvironment,
    ) -> Result<HostToolResolution, HostToolResolutionError> {
        Ok(HostToolResolution {
            adb: self.resolve_tool(HostTool::Adb, overrides.adb_path.as_deref(), environment)?,
            emulator: self.resolve_tool(HostTool::Emulator, overrides.emulator_path.as_deref(), environment)?,
        })
    }

    pub fn resolve_tool(
        &self,
        tool: HostTool,
        explicit_override: Option<&Path>,
        environment: &HostEnvironment,
    ) -> Result<ResolvedHostTool, HostToolResolutionError> {
        let resolved = |attempt: &SearchAttempt, search_attempts: &[SearchAttempt]| ResolvedHostTool {
            tool,
            executable_path: attempt.path.clone(),
            source: attempt.source,
            search_attempts: search_attempts.to_vec(),
        };
        if let Some(path) = explicit_override {
            let attempts = [SearchAttempt { path: path.to_path_buf(), source: HostToolSource::ExplicitOverride }];
            if !self.file_system.is_executable_file(path, environment.platform) {
                return Err(HostToolResolutionError {
                    kind: ResolutionErrorKind::ExplicitOverrideUnavailable,
                    tool,
                    message: format!("The explicit {} executable is unavailable.", tool.name()),
                    search_attempts: attempts.to_vec(),
                });
            }
            return Ok(resolved(&attempts[0], &attempts));
        }

        let attempts = search_attempts(tool, environment);
        // One adb in use: among the implicit locations (PATH, package manager, known SDK), an adb
        // in a real `platform-tools` folder beats a loose binary, so the platform-tools Trail
        // downloads wins over a stray copy. ANDROID_HOME / ANDROID_SDK_ROOT keep their place
        // (explicit choices).
        let mut first_loose = None;
        for (index, attempt) in attempts.iter().enumerate() {
            if !self.file_system.is_executable_file(&attempt.path, environment.platform) {
                continue;
            }
            let explicit_sdk =
                matches!(attempt.source, HostToolSource::AndroidHome | HostToolSource::AndroidSdkRoot);
            if tool == HostTool::Adb
                && !explicit_sdk
                && self.file_system.adb_installation(&attempt.path) == AdbInstallation::Loose
            {
                first_loose.get_or_insert(index);
                continue;
            }
            return Ok(resolved(attempt, &attempts[..=index]));
        }
        if let Some(index) = first_loose {
            return Ok(resolved(&attempts[index], &attempts[..=index]));
        }
        Err(HostToolResolutionError {
            kind: ResolutionErrorKind::ToolNotFound,
            tool,
            message: format!("The {} executable could not be resolved.", tool.name()),
            search_attempts: attempts,
        })
    }
}

fn search_attempts(tool: HostTool, environment: &HostEnvironment) -> Vec<SearchAttempt> {
    let platform = environment.platform;
    let executable = tool.executable_name(platform);
    let in_sdk = [tool.sdk_directory(), executable.as_str()];
    let mut attempts: Vec<(String, HostToolSource)> = Vec::new();
    for (name, source) in
        [("ANDROID_HOME", HostToolSource::AndroidHome), ("ANDROID_SDK_ROOT", HostToolSource::AndroidSdkRoot)]
    {
        if let Some(root) = environment.non_empty(name) {
            attempts.push((platform.join(root, &in_sdk), source));
        }
    }
    if let Some(path) = environment.value("PATH") {
        let directories = path.split(platform.path_list_separator()).filter(|directory| !directory.is_empty());
        for (index, directory) in directories.enumerate() {
            attempts.push((platform.join(directory, &[&executable]), HostToolSource::Path(index)));
        }
    }
    if tool == HostTool::Adb && platform == HostPlatform::Posix {
        for (index, directory) in environment.package_manager_directories.iter().enumerate() {
            attempts.push((platform.join(directory, &[&executable]), HostToolSource::PackageManager(index)));
        }
    }
    for root in environment.known_sdk_roots() {
        attempts.push((platform.join(&root, &in_sdk), HostToolSource::KnownLocation));
    }
    let mut seen = HashSet::new();
    attempts
        .into_iter()
        .filter(|(path, _)| {
            seen.insert(if platform == HostPlatform::Windows { path.to_lowercase() } else { path.clone() })
        })
        .map(|(path, source)| SearchAttempt { path: PathBuf::from(path), source })
        .collect()
}
