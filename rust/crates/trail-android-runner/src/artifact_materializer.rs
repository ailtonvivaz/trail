//! Admits an explicitly produced Runner APK into an immutable, content-addressed local cache.
//!
//! Selection and publication are intentionally independent of Gradle. Release packaging supplies a
//! packaged source; development tooling may supply an explicit build output after invoking the
//! wrapper itself.

use std::cmp::Reverse;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use tokio::sync::watch;
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_host::secure_fs::create_private_directory;
use trail_logging::{Area, LogValue, Logger};
use uuid::Uuid;

use crate::artifact::{
    AndroidRunnerArtifact, AndroidRunnerArtifactError, AndroidRunnerArtifactIdentities, AndroidRunnerArtifactInputs,
    AndroidRunnerArtifactManifest, standardized,
};
use crate::artifact_digest::AndroidRunnerArtifactDigest;
use crate::source_freshness::AndroidRunnerSourceFreshness;

static LOG: Logger = Logger::new(Area::Android, "runner.artifact");

type Materialized = Result<AndroidRunnerArtifact, AndroidRunnerArtifactError>;
type Flights = Arc<Mutex<HashMap<String, watch::Receiver<Option<Materialized>>>>>;

#[async_trait]
pub trait AndroidRunnerArtifactMaterializing: Send + Sync {
    async fn materialize(&self, inputs: AndroidRunnerArtifactInputs) -> Materialized;
}

#[derive(Debug, Default)]
pub struct AndroidRunnerArtifactMaterializer {
    /// Publications under way, by cache identity: callers for one identity share one.
    flights: Flights,
}

impl AndroidRunnerArtifactMaterializer {
    pub fn new() -> Self {
        Self::default()
    }
}

#[async_trait]
impl AndroidRunnerArtifactMaterializing for AndroidRunnerArtifactMaterializer {
    async fn materialize(&self, inputs: AndroidRunnerArtifactInputs) -> Materialized {
        let (selection, inputs) = tokio::task::spawn_blocking(move || {
            let selection = select_candidate(&inputs);
            (selection, inputs)
        })
        .await
        .map_err(|_| admission_failed("JoinError"))?;
        let selection = selection?;
        let cache_identity = cache_identity(&selection.manifest);

        let mut flight = {
            let mut flights = self.flights.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(flight) = flights.get(&cache_identity) {
                flight.clone()
            } else {
                let (sender, receiver) = watch::channel(None);
                flights.insert(cache_identity.clone(), receiver.clone());
                // Its own task: a caller that stops waiting does not stop a publication halfway.
                let landing = Landing { flights: Arc::clone(&self.flights), cache_identity: cache_identity.clone() };
                tokio::task::spawn_blocking(move || {
                    let result =
                        publish(&selection, &inputs.cache_directory, &landing.cache_identity, &inputs.identities);
                    drop(landing);
                    sender.send_replace(Some(result));
                });
                receiver
            }
        };
        let result = flight.wait_for(Option::is_some).await.map_err(|_| admission_failed("JoinError"))?;
        result.clone().unwrap_or_else(|| Err(admission_failed("JoinError")))
    }
}

/// Forgets a flight when its publication ends, however it ends.
struct Landing {
    flights: Flights,
    cache_identity: String,
}

impl Drop for Landing {
    fn drop(&mut self) {
        self.flights.lock().unwrap_or_else(PoisonError::into_inner).remove(&self.cache_identity);
    }
}

struct Candidate {
    root: PathBuf,
    manifest: AndroidRunnerArtifactManifest,
    priority: usize,
    diagnostics: Vec<SafeDiagnostic>,
}

/// Why one sidecar, or one cache entry, was refused.
#[derive(Debug, Clone, Copy)]
enum Rejection {
    Validation,
    Decoding,
    Io,
}

impl Rejection {
    fn cause_type(self) -> &'static str {
        match self {
            Self::Validation => "CandidateValidationError",
            Self::Decoding => "DecodingError",
            Self::Io => "IoError",
        }
    }
}

impl From<std::io::Error> for Rejection {
    fn from(_: std::io::Error) -> Self {
        Self::Io
    }
}

fn diagnostic(code: &str, message: &str, fields: &[(&str, &str)]) -> SafeDiagnostic {
    SafeDiagnostic::new(code, message, fields.iter().map(|(key, value)| DiagnosticField::new(*key, *value)).collect())
}

fn admission_failed(cause_type: &str) -> AndroidRunnerArtifactError {
    AndroidRunnerArtifactError::CacheAdmissionFailed(diagnostic(
        "android_runner_artifact_cache_admission_failed",
        "The Android Runner APK could not be admitted to the local cache.",
        &[("causeType", cause_type)],
    ))
}

fn select_candidate(inputs: &AndroidRunnerArtifactInputs) -> Result<Candidate, AndroidRunnerArtifactError> {
    let mut valid: Vec<Candidate> = Vec::new();
    let mut diagnostics = Vec::new();
    let mut stale_diagnostic: Option<SafeDiagnostic> = None;

    for (priority, source) in inputs.sources.iter().enumerate() {
        let kind = source.kind.as_str();
        let metadata = match std::fs::metadata(&source.root_directory) {
            Ok(metadata) => metadata,
            Err(error) => {
                LOG.debug("Android Runner artifact source absent", &[("error", LogValue::private(error))]);
                continue;
            }
        };
        if !metadata.is_dir() {
            diagnostics.push(diagnostic(
                "android_runner_artifact_source_not_directory",
                "An Android Runner artifact source is not a directory.",
                &[("sourceKind", kind)],
            ));
            continue;
        }

        let entries = std::fs::read_dir(&source.root_directory).and_then(|entries| {
            entries.map(|entry| entry.map(|entry| entry.file_name())).collect::<Result<Vec<_>, _>>()
        });
        let mut names = match entries {
            Ok(names) => names,
            Err(error) => {
                LOG.debug("Android Runner artifact source unreadable", &[("error", LogValue::private(error))]);
                diagnostics.push(diagnostic(
                    "android_runner_artifact_source_unreadable",
                    "An Android Runner artifact source could not be read.",
                    &[("sourceKind", kind)],
                ));
                continue;
            }
        };
        names.retain(|name| {
            let name = name.to_string_lossy();
            !name.starts_with('.') && name.ends_with(".manifest.json")
        });
        names.sort();

        for name in names {
            let manifest_path = source.root_directory.join(&name);
            let name = name.to_string_lossy();
            match admit(&manifest_path, &source.root_directory, &inputs.identities) {
                Ok(manifest) => {
                    // Not a broken candidate: an honest one for sources that moved on. Installing it
                    // would reuse the Runner the device already has.
                    let newer = source.source_project.as_deref().and_then(|project| {
                        let built_at = std::fs::symlink_metadata(&manifest_path)
                            .and_then(|metadata| metadata.modified())
                            .inspect_err(|error| {
                                LOG.debug(
                                    "android_runner_freshness_date_unreadable",
                                    &[("error", LogValue::private(error))],
                                );
                            })
                            .ok()?;
                        AndroidRunnerSourceFreshness::stale_input(project, built_at, &manifest.artifact_generation)
                    });
                    if let Some(newer) = newer {
                        let stale = diagnostic(
                            "android_runner_artifact_stale",
                            "The Android Runner APK is older than its sources; rebuild it before Trail installs it.",
                            &[
                                ("reason", "artifact_stale"),
                                ("sourceKind", kind),
                                ("changedInput", &newer.relative_path),
                                ("remediation", AndroidRunnerSourceFreshness::REMEDIATION),
                            ],
                        );
                        diagnostics.push(stale.clone());
                        stale_diagnostic.get_or_insert(stale);
                        continue;
                    }
                    valid.push(Candidate {
                        root: source.root_directory.clone(),
                        manifest,
                        priority,
                        diagnostics: Vec::new(),
                    });
                }
                Err(rejection) => diagnostics.push(diagnostic(
                    "android_runner_artifact_candidate_rejected",
                    "An Android Runner artifact candidate was rejected.",
                    &[("sourceKind", kind), ("manifest", &name), ("causeType", rejection.cause_type())],
                )),
            }
        }
    }

    // The highest version, then the earlier source, then the build identity.
    let selected = valid.into_iter().min_by(|left, right| {
        let key = |candidate: &Candidate| (Reverse(candidate.manifest.version_code), candidate.priority);
        key(left).cmp(&key(right)).then_with(|| left.manifest.build_identity.cmp(&right.manifest.build_identity))
    });
    match selected {
        Some(selected) => Ok(Candidate { diagnostics, ..selected }),
        None => {
            let diagnostic = stale_diagnostic.unwrap_or_else(|| {
                self::diagnostic(
                    "android_runner_artifact_unavailable",
                    "No usable packaged or explicitly built Android Runner APK was found.",
                    &[("sourceCount", &inputs.sources.len().to_string())],
                )
            });
            Err(AndroidRunnerArtifactError::NoUsableArtifact { diagnostic, rejected: diagnostics })
        }
    }
}

fn read_manifest(path: &Path) -> Result<AndroidRunnerArtifactManifest, Rejection> {
    serde_json::from_slice(&std::fs::read(path)?).map_err(|_| Rejection::Decoding)
}

/// A source sidecar whose identities hold and whose APK has the bytes it says.
fn admit(
    manifest_path: &Path,
    root: &Path,
    identities: &AndroidRunnerArtifactIdentities,
) -> Result<AndroidRunnerArtifactManifest, Rejection> {
    let manifest = read_manifest(manifest_path)?;
    let apk = validate(&manifest, root, identities)?;
    if AndroidRunnerArtifactDigest::hex_digest_of_file(&apk)? != manifest.apk_sha256.to_lowercase() {
        return Err(Rejection::Validation);
    }
    Ok(manifest)
}

fn validate(
    manifest: &AndroidRunnerArtifactManifest,
    root: &Path,
    identities: &AndroidRunnerArtifactIdentities,
) -> Result<PathBuf, Rejection> {
    let well_formed = manifest.format_version == AndroidRunnerArtifactManifest::CURRENT_FORMAT_VERSION
        && manifest.version_code > 0
        && !manifest.version_name.is_empty()
        && !manifest.artifact_generation.is_empty()
        && !manifest.build_identity.is_empty()
        && manifest.apk_sha256.len() == 64
        && manifest.apk_sha256.bytes().all(|byte| byte.is_ascii_hexdigit());
    let identified = manifest.application_id == identities.application_id
        && manifest.instrumentation_runner == identities.instrumentation_runner
        && manifest.metadata_provider_authority == identities.metadata_provider_authority
        && manifest.protocol_major == identities.protocol_major
        && manifest.protocol_minor == identities.protocol_minor;
    if !well_formed || !identified {
        return Err(Rejection::Validation);
    }

    let root = standardized(root);
    let apk = standardized(&root.join(&manifest.apk));
    let inside =
        !manifest.apk.is_empty() && !Path::new(&manifest.apk).has_root() && apk != root && apk.starts_with(&root);
    if !inside || !std::fs::metadata(&apk).is_ok_and(|metadata| !metadata.is_dir()) {
        return Err(Rejection::Validation);
    }
    Ok(apk)
}

fn cache_identity(manifest: &AndroidRunnerArtifactManifest) -> String {
    let canonical = [
        "android-runner-v1",
        &manifest.apk_sha256.to_lowercase(),
        &manifest.application_id,
        &manifest.instrumentation_runner,
        &manifest.metadata_provider_authority,
        &manifest.protocol_major.to_string(),
        &manifest.protocol_minor.to_string(),
        &manifest.version_code.to_string(),
        &manifest.artifact_generation,
        &manifest.build_identity,
    ]
    .join("\0");
    AndroidRunnerArtifactDigest::hex_digest(canonical.as_bytes())
}

enum PublishError {
    Artifact(AndroidRunnerArtifactError),
    Other(&'static str),
}

impl From<std::io::Error> for PublishError {
    fn from(_: std::io::Error) -> Self {
        Self::Other("IoError")
    }
}

impl From<Rejection> for PublishError {
    fn from(rejection: Rejection) -> Self {
        Self::Other(rejection.cause_type())
    }
}

fn publish(
    selection: &Candidate,
    cache_directory: &Path,
    cache_identity: &str,
    identities: &AndroidRunnerArtifactIdentities,
) -> Materialized {
    publish_entry(selection, cache_directory, cache_identity, identities).map_err(|error| match error {
        PublishError::Artifact(error) => error,
        PublishError::Other(cause_type) => admission_failed(cause_type),
    })
}

/// Removes a staging directory that did not become a cache entry.
struct Staging(PathBuf);

impl Drop for Staging {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.0)
            && error.kind() != std::io::ErrorKind::NotFound
        {
            LOG.debug("Android Runner artifact staging cleanup failed", &[("error", LogValue::private(error))]);
        }
    }
}

fn publish_entry(
    selection: &Candidate,
    cache_directory: &Path,
    cache_identity: &str,
    identities: &AndroidRunnerArtifactIdentities,
) -> Result<AndroidRunnerArtifact, PublishError> {
    create_private_directory(cache_directory).map_err(|_| PublishError::Other("HostError"))?;
    let destination = cache_directory.join(cache_identity);
    let published = canonical_manifest(&selection.manifest);
    let validate_entry =
        |root: &Path| validate_published(root, &published, cache_identity, identities, &selection.diagnostics);
    if destination.exists() {
        return validate_entry(&destination);
    }

    let staging_root = cache_directory.join(".staging");
    create_private_directory(&staging_root).map_err(|_| PublishError::Other("HostError"))?;
    let staging = Staging(staging_root.join(format!("{cache_identity}-{}", Uuid::new_v4())));
    create_private_directory(&staging.0).map_err(|_| PublishError::Other("HostError"))?;

    std::fs::copy(selection.root.join(&selection.manifest.apk), staging.0.join("runner.apk"))?;
    std::fs::write(staging.0.join("manifest.json"), encoded(&published)?)?;
    validate_entry(&staging.0)?;

    if let Err(error) = std::fs::rename(&staging.0, &destination) {
        // Another process may have won publication. Its immutable entry must validate.
        if !destination.exists() {
            return Err(error.into());
        }
        LOG.debug("Android Runner artifact published by another process", &[("error", LogValue::private(error))]);
    }
    validate_entry(&destination)
}

/// Pretty JSON with sorted keys and unescaped slashes, `"key" : value`: the shape of every cache
/// entry's `manifest.json`.
fn encoded(manifest: &AndroidRunnerArtifactManifest) -> Result<String, PublishError> {
    let serde_json::Value::Object(object) =
        serde_json::to_value(manifest).map_err(|_| PublishError::Other("EncodingError"))?
    else {
        return Err(PublishError::Other("EncodingError"));
    };
    let mut fields: Vec<_> = object.into_iter().collect();
    fields.sort_by(|left, right| left.0.cmp(&right.0));
    let lines: Vec<String> =
        fields.into_iter().map(|(key, value)| format!("  {} : {value}", serde_json::Value::String(key))).collect();
    Ok(format!("{{\n{}\n}}", lines.join(",\n")))
}

fn canonical_manifest(manifest: &AndroidRunnerArtifactManifest) -> AndroidRunnerArtifactManifest {
    AndroidRunnerArtifactManifest {
        apk: "runner.apk".to_owned(),
        apk_sha256: manifest.apk_sha256.to_lowercase(),
        ..manifest.clone()
    }
}

fn validate_published(
    root: &Path,
    expected: &AndroidRunnerArtifactManifest,
    cache_identity: &str,
    identities: &AndroidRunnerArtifactIdentities,
    diagnostics: &[SafeDiagnostic],
) -> Result<AndroidRunnerArtifact, PublishError> {
    let manifest = read_manifest(&root.join("manifest.json"))?;
    if manifest != *expected {
        return Err(PublishError::Artifact(AndroidRunnerArtifactError::CacheAdmissionFailed(diagnostic(
            "android_runner_artifact_cache_identity_conflict",
            "An Android Runner cache entry has conflicting metadata.",
            &[],
        ))));
    }
    let apk = validate(&manifest, root, identities)?;
    if AndroidRunnerArtifactDigest::hex_digest_of_file(&apk)? != manifest.apk_sha256 {
        return Err(PublishError::Artifact(AndroidRunnerArtifactError::CacheAdmissionFailed(diagnostic(
            "android_runner_artifact_cache_integrity_failed",
            "An Android Runner cache entry failed integrity validation.",
            &[],
        ))));
    }
    Ok(AndroidRunnerArtifact::new(root, manifest, cache_identity, diagnostics.to_vec()))
}
