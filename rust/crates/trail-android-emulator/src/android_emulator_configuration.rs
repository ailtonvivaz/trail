//! Where the Emulator provider keeps its files and how long it waits for each step.

use std::path::{Path, PathBuf};

use trail_android_runner::{
    AndroidRunnerArtifactIdentities, AndroidRunnerArtifactInputs, AndroidRunnerArtifactSource,
    AndroidRunnerArtifactSourceKind,
};
use trail_host::paths::TrailPaths;

use crate::files::standardized;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidEmulatorConfiguration {
    pub data_directory: PathBuf,
    pub development_artifact_directory: PathBuf,
    pub packaged_artifact_directory: PathBuf,
    pub guest_port: u16,
    pub boot_timeout_nanoseconds: u64,
    pub boot_poll_interval_nanoseconds: u64,
    /// How long a start or restart waits, after boot completes, for the launcher to be in front
    /// (capped by the boot deadline). A guest that never shows it (a setup wizard, a lock screen
    /// over another activity) is returned as booted once this runs out.
    pub launcher_settle_timeout_nanoseconds: u64,
    pub stop_timeout_nanoseconds: u64,
    pub stop_poll_interval_nanoseconds: u64,
    /// How often a Session on a locked device reads whether its user unlocked it.
    pub unlock_poll_interval_nanoseconds: u64,
    /// Safety net of a start or restart that waits for adb's device list to change: the wait ends on
    /// the tracker's signal, or after this long when no signal came (tracker down, or a change adb
    /// does not announce), and the list is read again.
    pub device_change_safety_interval_nanoseconds: u64,
}

impl AndroidEmulatorConfiguration {
    /// The given folders with every timing at its default.
    pub fn new(
        data_directory: impl AsRef<Path>,
        development_artifact_directory: impl AsRef<Path>,
        packaged_artifact_directory: impl AsRef<Path>,
    ) -> Self {
        Self {
            data_directory: standardized(data_directory.as_ref()),
            development_artifact_directory: standardized(development_artifact_directory.as_ref()),
            packaged_artifact_directory: standardized(packaged_artifact_directory.as_ref()),
            guest_port: 38_173,
            boot_timeout_nanoseconds: 180_000_000_000,
            boot_poll_interval_nanoseconds: 500_000_000,
            launcher_settle_timeout_nanoseconds: 20_000_000_000,
            stop_timeout_nanoseconds: 30_000_000_000,
            stop_poll_interval_nanoseconds: 250_000_000,
            unlock_poll_interval_nanoseconds: 1_000_000_000,
            device_change_safety_interval_nanoseconds: 2_000_000_000,
        }
    }

    /// The development layout for this process's environment and home.
    pub fn development_default() -> Self {
        Self::development_default_in(
            &|key| std::env::var(key).ok(),
            &trail_host::paths::user_home().unwrap_or_default(),
        )
    }

    /// The data folder this build resolves, the Runner artifact the Gradle project in this tree
    /// packages (or `TRAIL_RUNNER_ANDROID_ARTIFACTS`) and the packaged artifact beside it.
    pub fn development_default_in(environment: &dyn Fn(&str) -> Option<String>, home_directory: &Path) -> Self {
        let daemon_executable = std::env::current_exe().ok();
        let data_directory = trail_host::paths::resolve_data_home(
            environment,
            home_directory,
            daemon_executable.as_deref(),
            cfg!(debug_assertions),
        );

        let package_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..");
        let runner_root = package_root.join("android");
        let development_artifact_directory = match environment("TRAIL_RUNNER_ANDROID_ARTIFACTS") {
            Some(path) if !path.is_empty() => PathBuf::from(path),
            _ => runner_root.join("app").join("build").join("trail-artifacts"),
        };

        Self::new(data_directory, development_artifact_directory, runner_root.join("Artifacts"))
    }

    pub(crate) fn artifact_cache_directory(&self) -> PathBuf {
        TrailPaths::new(&self.data_directory).cache().join("android-runner")
    }

    /// Where the screen stream keeps the file the Emulator writes frames into (one per Session
    /// generation, removed at teardown).
    pub fn emulator_frames_directory(&self) -> PathBuf {
        TrailPaths::new(&self.data_directory).cache().join("emulator-frames")
    }

    /// The Gradle project behind the development artifact, when it sits where
    /// `packageRunnerArtifact` writes it (`<project>/app/build/trail-artifacts`). An artifact
    /// pointed at from elsewhere has no known sources and is not checked for freshness.
    pub(crate) fn development_source_project(&self) -> Option<PathBuf> {
        let artifacts = standardized(&self.development_artifact_directory);
        let build = artifacts.parent()?;
        let app = build.parent()?;
        let named = |path: &Path, name: &str| path.file_name().is_some_and(|file| file == name);
        if !(named(&artifacts, "trail-artifacts") && named(build, "build") && named(app, "app")) {
            return None;
        }
        app.parent().map(Path::to_path_buf)
    }

    /// Where the Runner APK comes from; physical devices install the same one.
    pub fn artifact_inputs(&self) -> AndroidRunnerArtifactInputs {
        AndroidRunnerArtifactInputs::new(
            self.artifact_cache_directory(),
            vec![
                AndroidRunnerArtifactSource::new(
                    &self.development_artifact_directory,
                    AndroidRunnerArtifactSourceKind::ExplicitDevelopment,
                    self.development_source_project(),
                ),
                AndroidRunnerArtifactSource::new(
                    &self.packaged_artifact_directory,
                    AndroidRunnerArtifactSourceKind::Packaged,
                    None,
                ),
            ],
            AndroidRunnerArtifactIdentities::approved(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_source_project_is_known_only_where_the_packaging_task_writes() {
        let packaged = AndroidEmulatorConfiguration::new("/data", "/repo/android/app/build/trail-artifacts", "/x");
        assert_eq!(packaged.development_source_project(), Some(PathBuf::from("/repo/android")));
        let elsewhere = AndroidEmulatorConfiguration::new("/data", "/tmp/runner", "/x");
        assert_eq!(elsewhere.development_source_project(), None);
    }

    #[test]
    fn caches_live_under_the_data_folder() {
        let configuration = AndroidEmulatorConfiguration::new("/data", "/dev", "/packaged");
        assert_eq!(configuration.artifact_cache_directory(), PathBuf::from("/data/cache/android-runner"));
        assert_eq!(configuration.emulator_frames_directory(), PathBuf::from("/data/cache/emulator-frames"));
        let inputs = configuration.artifact_inputs();
        assert_eq!(inputs.cache_directory, PathBuf::from("/data/cache/android-runner"));
        assert_eq!(inputs.sources.len(), 2);
        assert_eq!(inputs.sources[0].kind, AndroidRunnerArtifactSourceKind::ExplicitDevelopment);
        assert_eq!(inputs.sources[1].root_directory, PathBuf::from("/packaged"));
    }

    #[test]
    fn the_artifact_override_wins_in_the_development_layout() {
        let environment = |key: &str| (key == "TRAIL_RUNNER_ANDROID_ARTIFACTS").then(|| "/custom/runner".to_owned());
        let configuration = AndroidEmulatorConfiguration::development_default_in(&environment, Path::new("/Users/dev"));
        assert_eq!(configuration.development_artifact_directory, PathBuf::from("/custom/runner"));
        assert!(configuration.packaged_artifact_directory.ends_with("android/Artifacts"));
    }
}
