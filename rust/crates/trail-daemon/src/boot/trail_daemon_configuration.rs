//! What `traild` runs with: its data folder, where its runner sources are, and how it listens.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use trail_host::paths::{current_executable, resolve_data_home, resources_directory, standardized};
use trail_host::{DaemonInfrastructureError, DaemonInfrastructureResult};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "configuration");

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrailDaemonConfiguration {
    pub data_directory: PathBuf,
    pub ios_source_directory: PathBuf,
    pub microphone_driver_bundle: Option<PathBuf>,
    pub runner_android_source_directory: PathBuf,
    pub runner_android_development_artifact_directory: PathBuf,
    pub bind_host: String,
    pub bind_port: i64,
    pub managed_launch: bool,
}

impl TrailDaemonConfiguration {
    /// The configuration `traild` runs with. It takes no arguments; everything comes from the
    /// environment and the installation.
    pub fn resolve(
        arguments: &[String],
        environment: &HashMap<String, String>,
        home_directory: &Path,
    ) -> DaemonInfrastructureResult<Self> {
        if !arguments.is_empty() {
            return Err(DaemonInfrastructureError::invalid_state("traild_does_not_accept_arguments"));
        }
        let variable = |key: &str| environment.get(key).cloned();
        let executable = current_executable();
        let data_directory =
            resolve_data_home(&variable, home_directory, executable.as_deref(), Self::is_development_build());
        let resources = resources_directory(executable.as_deref());
        let package_root = Self::development_package_root();
        let ios_source_directory = Self::runner_sources(
            "ios",
            environment.get("TRAIL_IOS_SOURCE").map(String::as_str),
            Self::is_development_build(),
            resources.as_deref(),
            &package_root,
            &Self::directory_exists,
        );
        let runner_android_source_directory = Self::runner_sources(
            "android",
            environment.get("TRAIL_RUNNER_ANDROID_SOURCE").map(String::as_str),
            false,
            resources.as_deref(),
            &package_root,
            &Self::directory_exists,
        );
        let runner_android_development_artifact_directory = Self::android_development_artifacts(
            &runner_android_source_directory,
            environment.get("TRAIL_RUNNER_ANDROID_SOURCE").map(String::as_str),
            environment.get("TRAIL_RUNNER_ANDROID_ARTIFACTS").map(String::as_str),
            Self::is_development_build(),
            &package_root,
            &Self::has_packaged_android_artifact,
        );
        Ok(Self {
            data_directory: standardized(&data_directory),
            ios_source_directory: standardized(&ios_source_directory),
            microphone_driver_bundle: Self::microphone_driver_bundle(
                environment.get("TRAIL_MICROPHONE_DRIVER").map(String::as_str),
                resources.as_deref(),
                &Self::directory_exists,
            ),
            runner_android_source_directory: standardized(&runner_android_source_directory),
            runner_android_development_artifact_directory: standardized(&runner_android_development_artifact_directory),
            bind_host: "127.0.0.1".to_owned(),
            bind_port: 0,
            managed_launch: environment.get("TRAIL_DAEMON_MANAGED").map(String::as_str) == Some("1"),
        })
    }

    /// Where the runner sources named `name` are: the override, the worktree in a development
    /// build that prefers it, the installation's copy, or the worktree.
    pub fn runner_sources(
        name: &str,
        override_path: Option<&str>,
        prefer_development_tree: bool,
        resources_directory: Option<&Path>,
        package_root: &Path,
        directory_exists: &dyn Fn(&Path) -> bool,
    ) -> PathBuf {
        if let Some(override_path) = override_path.filter(|path| !path.is_empty()) {
            return absolute(override_path);
        }
        let development = package_root.join(name);
        if prefer_development_tree && directory_exists(&development) {
            LOG.debug(
                "runner_sources_from_worktree",
                &[("name", LogValue::private(name)), ("dir", LogValue::private(development.display()))],
            );
            return standardized(&development);
        }
        if let Some(bundled) = Self::bundled_runner_sources(name, resources_directory, directory_exists) {
            return bundled;
        }
        development
    }

    /// The virtual microphone driver: the override, or the one inside the app bundle.
    pub fn microphone_driver_bundle(
        override_path: Option<&str>,
        resources_directory: Option<&Path>,
        directory_exists: &dyn Fn(&Path) -> bool,
    ) -> Option<PathBuf> {
        if let Some(override_path) = override_path.filter(|path| !path.is_empty()) {
            return Some(standardized(&absolute(override_path)));
        }
        let resources_directory = resources_directory?;
        if resources_directory.file_name().is_none_or(|name| name != "Resources") {
            return None;
        }
        let bundled = resources_directory.parent()?.join("Library/Audio/TrailMicrophone.driver");
        directory_exists(&bundled).then(|| standardized(&bundled))
    }

    /// Where the Android Runner's built artifacts are: the override, the worktree's when a
    /// development build has them, or the ones beside the sources.
    pub fn android_development_artifacts(
        source_directory: &Path,
        source_override: Option<&str>,
        artifacts_override: Option<&str>,
        development_build: bool,
        package_root: &Path,
        has_packaged_artifact: &dyn Fn(&Path) -> bool,
    ) -> PathBuf {
        if let Some(artifacts_override) = artifacts_override.filter(|path| !path.is_empty()) {
            return absolute(artifacts_override);
        }
        if development_build && source_override.is_none_or(str::is_empty) {
            let worktree = Self::android_artifact_directory(&package_root.join("android"));
            if has_packaged_artifact(&worktree) {
                let bundled = Self::android_artifact_directory(source_directory);
                if standardized(&worktree) != standardized(&bundled) {
                    LOG.debug(
                        "android_runner_artifacts_from_worktree",
                        &[("dir", LogValue::private(worktree.display()))],
                    );
                }
                return worktree;
            }
            LOG.debug("android_runner_artifacts_worktree_absent", &[("dir", LogValue::private(worktree.display()))]);
        }
        Self::android_artifact_directory(source_directory)
    }

    fn android_artifact_directory(project: &Path) -> PathBuf {
        project.join("app").join("build").join("trail-artifacts")
    }

    pub fn has_packaged_android_artifact(directory: &Path) -> bool {
        match std::fs::read_dir(directory) {
            Ok(entries) => entries
                .filter_map(Result::ok)
                .any(|entry| entry.file_name().to_string_lossy().ends_with(".manifest.json")),
            Err(_) => false,
        }
    }

    pub fn is_development_build() -> bool {
        cfg!(debug_assertions)
    }

    fn bundled_runner_sources(
        name: &str,
        resources_directory: Option<&Path>,
        directory_exists: &dyn Fn(&Path) -> bool,
    ) -> Option<PathBuf> {
        let candidate = resources_directory?.join("runners").join(name);
        directory_exists(&candidate).then(|| standardized(&candidate))
    }

    pub fn directory_exists(path: &Path) -> bool {
        path.is_dir()
    }

    /// The repository this build was made from.
    pub fn development_package_root() -> PathBuf {
        standardized(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../.."))
    }
}

/// A path given by the user, relative paths taken from the current folder.
fn absolute(path: &str) -> PathBuf {
    let path = Path::new(path);
    if path.is_absolute() {
        return path.to_path_buf();
    }
    std::env::current_dir().map(|current| current.join(path)).unwrap_or_else(|_| path.to_path_buf())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn traild_takes_no_arguments() {
        let error = TrailDaemonConfiguration::resolve(&["--port".to_owned()], &HashMap::new(), Path::new("/Users/dev"))
            .unwrap_err();
        assert_eq!(error, DaemonInfrastructureError::invalid_state("traild_does_not_accept_arguments"));
    }

    #[test]
    fn the_environment_names_the_data_folder_and_the_managed_launch() {
        let environment = HashMap::from([
            ("TRAIL_HOME".to_owned(), "/tmp/trail-home/../trail-home".to_owned()),
            ("TRAIL_DAEMON_MANAGED".to_owned(), "1".to_owned()),
        ]);
        let configuration = TrailDaemonConfiguration::resolve(&[], &environment, Path::new("/Users/dev")).unwrap();
        assert_eq!(configuration.data_directory, std::path::absolute("/tmp/trail-home").unwrap());
        assert!(configuration.managed_launch);
        assert_eq!(configuration.bind_host, "127.0.0.1");
        assert_eq!(configuration.bind_port, 0);
    }
}
