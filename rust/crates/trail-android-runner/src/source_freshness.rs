//! Whether a development Runner APK was built from the Runner sources as they are now.
//!
//! The daemon never runs Gradle, so a Kotlin change without `packageRunnerArtifact` would ship the
//! stale APK under the stale identity, and the device would keep the old Runner. The APK's
//! `artifactGeneration` is `sha256-<fingerprint>` of the Gradle inputs
//! (`android/app/build.gradle.kts`, `runnerInputFingerprint`), so the answer is the same
//! fingerprint recomputed here: equal = fresh, different = stale.
//!
//! A modification time newer than the manifest only says it is worth hashing. It is never the
//! verdict: a checkout or `touch` that leaves the content as it was makes Gradle skip the task (up
//! to date), so a stale verdict from times alone could never be cleared (measured).

use std::path::{Path, PathBuf};
use std::time::SystemTime;

use trail_logging::{Area, LogValue, Logger};

use crate::artifact::standardized;
use crate::artifact_digest::AndroidRunnerArtifactDigest;

static LOG: Logger = Logger::new(Area::Android, "runner.artifact");

/// An input that moved on since the artifact was built.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRunnerStaleInput {
    /// Relative to the project root; safe to report (no user path).
    pub relative_path: String,
}

/// One file the Gradle fingerprint reads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidRunnerSourceInput {
    pub relative_path: String,
    pub path: PathBuf,
}

pub struct AndroidRunnerSourceFreshness;

impl AndroidRunnerSourceFreshness {
    pub const REMEDIATION: &'static str = "cd android && ./gradlew :app:packageRunnerArtifact";

    /// Relative to the Gradle project root, mirroring `runnerFingerprintInputs`.
    pub const BUILD_INPUT_FILES: [&'static str; 5] = [
        "app/build.gradle.kts",
        "build.gradle.kts",
        "settings.gradle.kts",
        "gradle.properties",
        "gradle/wrapper/gradle-wrapper.properties",
    ];
    pub const SOURCE_TREE: &'static str = "app/src";

    /// An input newer than `built_at` whose content no longer matches `artifact_generation`;
    /// `None` when the artifact describes the sources. A project that cannot be read is not
    /// reported stale: the identity checks at install and handshake still hold, and the failure is
    /// logged.
    pub fn stale_input(
        project: &Path,
        built_at: SystemTime,
        artifact_generation: &str,
    ) -> Option<AndroidRunnerStaleInput> {
        let inputs = Self::input_files(project);
        let newer = inputs.iter().find(|input| modified(&input.path).is_some_and(|date| date > built_at))?;
        let fingerprint = Self::fingerprint(&inputs)?;
        if format!("sha256-{fingerprint}") == artifact_generation {
            LOG.debug("android_runner_freshness_times_only", &[("path", LogValue::private(&newer.relative_path))]);
            return None;
        }
        Some(AndroidRunnerStaleInput { relative_path: newer.relative_path.clone() })
    }

    /// Every input file, sorted by relative path the way Gradle's fingerprint sorts them. Hidden
    /// files are skipped like Gradle's default excludes (`.DS_Store`, `._*`).
    pub fn input_files(project: &Path) -> Vec<AndroidRunnerSourceInput> {
        let mut inputs: Vec<_> = Self::BUILD_INPUT_FILES
            .iter()
            .filter_map(|relative| {
                let path = project.join(relative);
                is_regular_file(&path).then(|| AndroidRunnerSourceInput { relative_path: (*relative).to_owned(), path })
            })
            .collect();
        let tree = standardized(&project.join(Self::SOURCE_TREE));
        collect_tree(&tree, Self::SOURCE_TREE, &mut inputs);
        inputs.sort_by(|left, right| left.relative_path.cmp(&right.relative_path));
        inputs
    }

    /// The Gradle fingerprint: for each file, its path length (i32, big endian), its path, its size
    /// (i64, big endian) and its bytes, hashed with SHA-256.
    pub fn fingerprint(inputs: &[AndroidRunnerSourceInput]) -> Option<String> {
        let mut stream = Vec::new();
        for input in inputs {
            let contents = match std::fs::read(&input.path) {
                Ok(contents) => contents,
                Err(error) => {
                    LOG.debug(
                        "android_runner_freshness_input_unreadable",
                        &[("path", LogValue::private(&input.relative_path)), ("error", LogValue::private(error))],
                    );
                    return None;
                }
            };
            let path = input.relative_path.as_bytes();
            stream.extend_from_slice(&(path.len() as i32).to_be_bytes());
            stream.extend_from_slice(path);
            stream.extend_from_slice(&(contents.len() as i64).to_be_bytes());
            stream.extend_from_slice(&contents);
        }
        Some(AndroidRunnerArtifactDigest::hex_digest(&stream))
    }
}

/// The regular files under `directory`, not following links. A directory that does not exist has
/// none.
fn collect_tree(directory: &Path, relative: &str, inputs: &mut Vec<AndroidRunnerSourceInput>) {
    let entries = match std::fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return,
        Err(error) => {
            LOG.debug("android_runner_freshness_tree_unreadable", &[("error", LogValue::private(error))]);
            return;
        }
    };
    for entry in entries {
        let entry = match entry {
            Ok(entry) => entry,
            Err(error) => {
                LOG.debug("android_runner_freshness_tree_unreadable", &[("error", LogValue::private(error))]);
                continue;
            }
        };
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') {
            continue;
        }
        let path = entry.path();
        let relative = format!("{relative}/{name}");
        if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            collect_tree(&path, &relative, inputs);
        } else if is_regular_file(&path) {
            inputs.push(AndroidRunnerSourceInput { relative_path: relative, path });
        }
    }
}

/// A link is not a regular file.
fn is_regular_file(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_file())
}

fn modified(path: &Path) -> Option<SystemTime> {
    match std::fs::symlink_metadata(path).and_then(|metadata| metadata.modified()) {
        Ok(date) => Some(date),
        Err(error) => {
            LOG.debug("android_runner_freshness_date_unreadable", &[("error", LogValue::private(error))]);
            None
        }
    }
}
