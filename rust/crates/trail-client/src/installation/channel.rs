use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::{NativeInstallation, TrailProduct, TrailProductVersion};

const RELEASES: &str = "https://github.com/ailtonvivaz/Trail/releases";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TrailInstallationChannel {
    Homebrew,
    App,
    Standalone,
}

impl TrailInstallationChannel {
    pub const ALL: [Self; 3] = [Self::Homebrew, Self::App, Self::Standalone];
    /// Where a person downloads a newer Trail.
    pub const RELEASES_URL: &'static str = RELEASES;

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Homebrew => "homebrew",
            Self::App => "app",
            Self::Standalone => "standalone",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|channel| channel.as_str() == raw)
    }

    pub fn detect(executable: Option<&Path>) -> Self {
        let components = resolved_components(executable);
        if is_brew_installation(&components, "Cellar") || is_brew_installation(&components, "Caskroom") {
            return Self::Homebrew;
        }
        if is_inside_app(&components) { Self::App } else { Self::Standalone }
    }

    /// The enclosing `.app` of an executable inside one (`…/Trail.app/Contents/MacOS/trail` →
    /// `…/Trail.app`), symlinks resolved; `None` outside an app bundle.
    pub fn app_bundle(executable: Option<&Path>) -> Option<PathBuf> {
        let resolved = resolve_links(executable?);
        is_inside_app(&names(&resolved)).then(|| resolved.ancestors().nth(3).map(Path::to_path_buf))?
    }

    /// The `trail` Homebrew keeps linked across upgrades (`<prefix>/bin/trail`) for an executable
    /// inside its Cellar or Caskroom; `None` for any other installation.
    pub fn homebrew_stable_path(executable: Option<&Path>) -> Option<PathBuf> {
        let resolved = resolve_links(executable?);
        let parts: Vec<_> = resolved.components().collect();
        for directory in ["Cellar", "Caskroom"] {
            let found = parts
                .windows(2)
                .position(|pair| pair[0].as_os_str() == directory && pair[1].as_os_str() == TrailProduct::FORMULA_NAME);
            if let Some(index) = found {
                let prefix: PathBuf = parts[..index].iter().collect();
                return Some(prefix.join("bin").join(TrailProduct::COMMAND_NAME));
            }
        }
        None
    }

    pub fn update_instruction(self, executable: Option<&Path>) -> String {
        match self {
            Self::Homebrew => {
                let components = resolved_components(executable);
                let option = if is_brew_installation(&components, "Caskroom") { "--cask " } else { "" };
                format!("brew upgrade {option}{}", TrailProduct::FORMULA_NAME)
            }
            Self::Standalone if executable.and_then(NativeInstallation::for_executable).is_some() => {
                let installer = if cfg!(windows) { "install.ps1" } else { "install.sh" };
                format!("Run the {installer} installer again from the release for your system at {RELEASES}")
            }
            Self::App | Self::Standalone => format!("Download the latest release from {RELEASES}"),
        }
    }

    pub(super) fn homebrew_version(resolved: &Path) -> Option<String> {
        let parts = names(resolved);
        let triple = parts.windows(3).find(|parts| {
            matches!(parts[0].as_str(), "Cellar" | "Caskroom") && parts[1] == TrailProduct::FORMULA_NAME
        })?;
        let version = &triple[2];
        TrailProductVersion::new(version).components().map(|_| version.clone())
    }
}

/// `path` with its links resolved, or as given when it does not exist.
pub(super) fn resolve_links(path: &Path) -> PathBuf {
    trail_host::paths::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn names(path: &Path) -> Vec<String> {
    path.components().map(|part| part.as_os_str().to_string_lossy().into_owned()).collect()
}

fn resolved_components(executable: Option<&Path>) -> Vec<String> {
    executable.map(|path| names(&resolve_links(path))).unwrap_or_default()
}

fn is_inside_app(components: &[String]) -> bool {
    let count = components.len();
    count >= 4
        && components[count - 3] == "Contents"
        && components[count - 2] == "MacOS"
        && components[count - 4].to_lowercase().ends_with(".app")
}

fn is_brew_installation(components: &[String], directory: &str) -> bool {
    components.windows(2).any(|pair| pair[0] == directory && pair[1] == TrailProduct::FORMULA_NAME)
}
