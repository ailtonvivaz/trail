//! The Runner APK as an artifact: what the packaging task writes beside it, where Trail looks for
//! it and what comes out of the cache.

use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use trail_base::{TrailError, TrailErrorCode};
use trail_device::SafeDiagnostic;

/// The version of the private protocol between Trail and its Runner. Independent from the public
/// daemon protocol.
pub const ANDROID_RUNNER_PROTOCOL_MAJOR: u16 = 0;
pub const ANDROID_RUNNER_PROTOCOL_MINOR: u16 = 2;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AndroidRunnerArtifactIdentities {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    #[serde(rename = "instrumentationRunner")]
    pub instrumentation_runner: String,
    #[serde(rename = "metadataProviderAuthority")]
    pub metadata_provider_authority: String,
    #[serde(rename = "protocolMajor")]
    pub protocol_major: i64,
    #[serde(rename = "protocolMinor")]
    pub protocol_minor: i64,
}

impl AndroidRunnerArtifactIdentities {
    /// The identities of the Runner built from this tree.
    pub fn approved() -> Self {
        Self {
            application_id: "app.vivaz.trail.runner".to_owned(),
            instrumentation_runner: "app.vivaz.trail.runner.TrailRunnerInstrumentation".to_owned(),
            metadata_provider_authority: "app.vivaz.trail.runner.metadata".to_owned(),
            protocol_major: i64::from(ANDROID_RUNNER_PROTOCOL_MAJOR),
            protocol_minor: i64::from(ANDROID_RUNNER_PROTOCOL_MINOR),
        }
    }
}

/// Sidecar emitted by the explicit Android Runner packaging task.
///
/// It belongs beside the APK; building it is never a side effect of Session creation.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AndroidRunnerArtifactManifest {
    #[serde(rename = "formatVersion")]
    pub format_version: i64,
    #[serde(rename = "artifactGeneration")]
    pub artifact_generation: String,
    #[serde(rename = "buildIdentity")]
    pub build_identity: String,
    #[serde(rename = "applicationID")]
    pub application_id: String,
    #[serde(rename = "instrumentationRunner")]
    pub instrumentation_runner: String,
    #[serde(rename = "metadataProviderAuthority")]
    pub metadata_provider_authority: String,
    #[serde(rename = "protocolMajor")]
    pub protocol_major: i64,
    #[serde(rename = "protocolMinor")]
    pub protocol_minor: i64,
    #[serde(rename = "versionCode")]
    pub version_code: i64,
    #[serde(rename = "versionName")]
    pub version_name: String,
    pub apk: String,
    #[serde(rename = "apkSHA256")]
    pub apk_sha256: String,
}

impl AndroidRunnerArtifactManifest {
    pub const CURRENT_FORMAT_VERSION: i64 = 1;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidRunnerArtifactSourceKind {
    ExplicitDevelopment,
    Packaged,
}

impl AndroidRunnerArtifactSourceKind {
    pub const ALL: [Self; 2] = [Self::ExplicitDevelopment, Self::Packaged];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ExplicitDevelopment => "explicitDevelopment",
            Self::Packaged => "packaged",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidRunnerArtifactSource {
    pub root_directory: PathBuf,
    pub kind: AndroidRunnerArtifactSourceKind,
    /// The Gradle project that produced a development artifact. When set, an artifact older than
    /// any of the project's build inputs is stale and is never installed or reused: the daemon does
    /// not run Gradle, so a Kotlin change without `packageRunnerArtifact` would ship the previous
    /// APK under the previous identity, and the device would keep the old Runner.
    pub source_project: Option<PathBuf>,
}

impl AndroidRunnerArtifactSource {
    pub fn new(
        root_directory: impl AsRef<Path>,
        kind: AndroidRunnerArtifactSourceKind,
        source_project: Option<PathBuf>,
    ) -> Self {
        Self {
            root_directory: standardized(root_directory.as_ref()),
            kind,
            source_project: source_project.map(|project| standardized(&project)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidRunnerArtifactInputs {
    pub cache_directory: PathBuf,
    pub sources: Vec<AndroidRunnerArtifactSource>,
    pub identities: AndroidRunnerArtifactIdentities,
}

impl AndroidRunnerArtifactInputs {
    pub fn new(
        cache_directory: impl AsRef<Path>,
        sources: Vec<AndroidRunnerArtifactSource>,
        identities: AndroidRunnerArtifactIdentities,
    ) -> Self {
        Self { cache_directory: standardized(cache_directory.as_ref()), sources, identities }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidRunnerArtifact {
    pub root_directory: PathBuf,
    pub manifest: AndroidRunnerArtifactManifest,
    pub cache_identity: String,
    pub diagnostics: Vec<SafeDiagnostic>,
}

impl AndroidRunnerArtifact {
    pub fn new(
        root_directory: impl AsRef<Path>,
        manifest: AndroidRunnerArtifactManifest,
        cache_identity: impl Into<String>,
        diagnostics: Vec<SafeDiagnostic>,
    ) -> Self {
        Self {
            root_directory: standardized(root_directory.as_ref()),
            manifest,
            cache_identity: cache_identity.into(),
            diagnostics,
        }
    }

    pub fn apk_path(&self) -> PathBuf {
        self.root_directory.join(&self.manifest.apk)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AndroidRunnerArtifactError {
    #[error("{}", .diagnostic.message)]
    NoUsableArtifact { diagnostic: SafeDiagnostic, rejected: Vec<SafeDiagnostic> },
    #[error("{}", .0.message)]
    CacheAdmissionFailed(SafeDiagnostic),
}

impl AndroidRunnerArtifactError {
    pub fn diagnostic(&self) -> &SafeDiagnostic {
        match self {
            Self::NoUsableArtifact { diagnostic, .. } | Self::CacheAdmissionFailed(diagnostic) => diagnostic,
        }
    }

    pub fn trail_error(&self) -> TrailError {
        let diagnostic = self.diagnostic();
        diagnostic
            .fields
            .iter()
            .fold(TrailError::new(TrailErrorCode::RunnerBuildFailed, diagnostic.message.clone()), |error, field| {
                error.detail(field.key.clone(), field.value.clone())
            })
    }
}

impl From<AndroidRunnerArtifactError> for TrailError {
    fn from(error: AndroidRunnerArtifactError) -> Self {
        error.trail_error()
    }
}

/// `path` made absolute, with `.` and `..` resolved by name. Links are not followed.
pub(crate) fn standardized(path: &Path) -> PathBuf {
    // Only an empty path, or a missing working directory, cannot be made absolute.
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
