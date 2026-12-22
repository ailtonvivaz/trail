use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use trail_android_runner::{
    AndroidRunnerArtifact, AndroidRunnerArtifactDigest, AndroidRunnerArtifactError, AndroidRunnerArtifactIdentities,
    AndroidRunnerArtifactInputs, AndroidRunnerArtifactManifest, AndroidRunnerArtifactMaterializer,
    AndroidRunnerArtifactMaterializing, AndroidRunnerArtifactSource, AndroidRunnerArtifactSourceKind,
    AndroidRunnerSourceFreshness,
};
use trail_base::TrailErrorCode;
use trail_device::{DiagnosticField, SafeDiagnostic};

const DEVELOPMENT: AndroidRunnerArtifactSourceKind = AndroidRunnerArtifactSourceKind::ExplicitDevelopment;
const PACKAGED: AndroidRunnerArtifactSourceKind = AndroidRunnerArtifactSourceKind::Packaged;

struct Fixture {
    directory: tempfile::TempDir,
}

impl Fixture {
    fn new() -> Self {
        Self { directory: tempfile::tempdir().unwrap() }
    }

    fn path(&self, relative: &str) -> PathBuf {
        self.directory.path().join(relative)
    }

    fn inputs(&self, sources: Vec<AndroidRunnerArtifactSource>) -> AndroidRunnerArtifactInputs {
        AndroidRunnerArtifactInputs::new(self.path("cache"), sources, AndroidRunnerArtifactIdentities::approved())
    }

    async fn materialize(
        &self,
        sources: Vec<AndroidRunnerArtifactSource>,
    ) -> Result<AndroidRunnerArtifact, AndroidRunnerArtifactError> {
        AndroidRunnerArtifactMaterializer::new().materialize(self.inputs(sources)).await
    }
}

struct Written<'a> {
    version_code: i64,
    build_identity: &'a str,
    payload: &'a str,
    digest: Option<String>,
    generation: Option<&'a str>,
}

impl Default for Written<'_> {
    fn default() -> Self {
        Self { version_code: 1, build_identity: "build", payload: "apk", digest: None, generation: None }
    }
}

fn write_artifact(root: &Path, written: Written<'_>) {
    std::fs::create_dir_all(root).unwrap();
    std::fs::write(root.join("trail-runner.apk"), written.payload).unwrap();
    let identities = AndroidRunnerArtifactIdentities::approved();
    let manifest = AndroidRunnerArtifactManifest {
        format_version: AndroidRunnerArtifactManifest::CURRENT_FORMAT_VERSION,
        artifact_generation: written
            .generation
            .map_or_else(|| format!("generation-{}-{}", written.version_code, written.build_identity), str::to_owned),
        build_identity: written.build_identity.to_owned(),
        application_id: identities.application_id,
        instrumentation_runner: identities.instrumentation_runner,
        metadata_provider_authority: identities.metadata_provider_authority,
        protocol_major: identities.protocol_major,
        protocol_minor: identities.protocol_minor,
        version_code: written.version_code,
        version_name: format!("1.0.{}", written.version_code),
        apk: "trail-runner.apk".to_owned(),
        apk_sha256: written
            .digest
            .unwrap_or_else(|| AndroidRunnerArtifactDigest::hex_digest(written.payload.as_bytes())),
    };
    std::fs::write(root.join("trail-runner.manifest.json"), serde_json::to_vec_pretty(&manifest).unwrap()).unwrap();
}

fn write_file(path: &Path, contents: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, contents).unwrap();
}

fn set_modified_seconds_ago(path: &Path, seconds: u64) {
    let file = std::fs::File::options().write(true).open(path).unwrap();
    file.set_modified(SystemTime::now() - Duration::from_secs(seconds)).unwrap();
}

fn source(root: &Path, kind: AndroidRunnerArtifactSourceKind) -> AndroidRunnerArtifactSource {
    AndroidRunnerArtifactSource::new(root, kind, None)
}

fn codes(diagnostics: &[SafeDiagnostic]) -> Vec<&str> {
    diagnostics.iter().map(|diagnostic| diagnostic.code.as_str()).collect()
}

#[test]
fn the_digest_matches_standard_vectors() {
    assert_eq!(
        AndroidRunnerArtifactDigest::hex_digest(b""),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    assert_eq!(
        AndroidRunnerArtifactDigest::hex_digest(b"abc"),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
}

#[tokio::test]
async fn a_packaged_apk_is_copied_to_an_immutable_content_addressed_cache() {
    let fixture = Fixture::new();
    let packaged = fixture.path("packaged");
    write_artifact(&packaged, Written { version_code: 4, payload: "release-apk", ..Default::default() });
    let materializer = AndroidRunnerArtifactMaterializer::new();
    let inputs = fixture.inputs(vec![source(&packaged, PACKAGED)]);
    let first = materializer.materialize(inputs.clone()).await.unwrap();
    let second = materializer.materialize(inputs.clone()).await.unwrap();

    assert_eq!(first, second);
    assert_eq!(first.root_directory.parent().unwrap(), inputs.cache_directory);
    assert_eq!(first.root_directory.file_name().unwrap().to_str().unwrap(), first.cache_identity);
    assert_eq!(first.apk_path().file_name().unwrap(), "runner.apk");
    assert_eq!(std::fs::read(first.apk_path()).unwrap(), b"release-apk");
    assert_eq!(first.manifest.version_code, 4);
    let published = std::fs::read_to_string(first.root_directory.join("manifest.json")).unwrap();
    assert!(published.starts_with("{\n  \"apk\" : \"runner.apk\",\n  \"apkSHA256\" : \""), "{published}");
    assert_eq!(std::fs::read_dir(inputs.cache_directory.join(".staging")).unwrap().count(), 0);
}

#[tokio::test]
async fn concurrent_callers_share_one_publication() {
    let fixture = Fixture::new();
    let packaged = fixture.path("packaged");
    write_artifact(&packaged, Written::default());
    let materializer = AndroidRunnerArtifactMaterializer::new();
    let inputs = fixture.inputs(vec![source(&packaged, PACKAGED)]);
    let (first, second) =
        tokio::join!(materializer.materialize(inputs.clone()), materializer.materialize(inputs.clone()));
    assert_eq!(first.unwrap(), second.unwrap());
}

#[tokio::test]
async fn the_highest_version_wins_and_equal_versions_prefer_the_earlier_source() {
    let fixture = Fixture::new();
    let (development, packaged) = (fixture.path("development"), fixture.path("packaged"));
    write_artifact(
        &development,
        Written { version_code: 7, build_identity: "dev-build", payload: "dev", ..Default::default() },
    );
    write_artifact(
        &packaged,
        Written { version_code: 7, build_identity: "packaged-build", payload: "packaged", ..Default::default() },
    );
    let artifact =
        fixture.materialize(vec![source(&development, DEVELOPMENT), source(&packaged, PACKAGED)]).await.unwrap();
    assert_eq!(artifact.manifest.build_identity, "dev-build");
    assert_eq!(std::fs::read(artifact.apk_path()).unwrap(), b"dev");

    write_artifact(
        &packaged,
        Written { version_code: 8, build_identity: "newer", payload: "newer", ..Default::default() },
    );
    let artifact =
        fixture.materialize(vec![source(&development, DEVELOPMENT), source(&packaged, PACKAGED)]).await.unwrap();
    assert_eq!(artifact.manifest.build_identity, "newer");
}

#[tokio::test]
async fn a_rejected_sidecar_is_a_safe_diagnostic_when_another_candidate_is_usable() {
    let fixture = Fixture::new();
    let root = fixture.path("source");
    write_artifact(&root, Written::default());
    std::fs::write(root.join("broken.manifest.json"), "not-json").unwrap();
    let artifact = fixture.materialize(vec![source(&root, PACKAGED)]).await.unwrap();

    assert_eq!(codes(&artifact.diagnostics), ["android_runner_artifact_candidate_rejected"]);
    let fields = &artifact.diagnostics[0].fields;
    assert!(fields.iter().any(|field| field.key == "manifest" && field.value == "broken.manifest.json"));
    let private = fixture.directory.path().to_str().unwrap();
    assert!(!fields.iter().any(|field| field.value.contains(private)));
}

#[tokio::test]
async fn a_checksum_mismatch_is_rejected_before_cache_admission() {
    let fixture = Fixture::new();
    let root = fixture.path("source");
    write_artifact(&root, Written { digest: Some("0".repeat(64)), ..Default::default() });
    let error = fixture.materialize(vec![source(&root, PACKAGED)]).await.unwrap_err();
    assert_eq!(error.diagnostic().code, "android_runner_artifact_unavailable");
    let AndroidRunnerArtifactError::NoUsableArtifact { rejected, .. } = error else {
        panic!("expected an unavailable artifact");
    };
    assert_eq!(codes(&rejected), ["android_runner_artifact_candidate_rejected"]);
    assert!(!fixture.path("cache").exists());
}

#[tokio::test]
async fn a_tampered_cache_entry_is_refused() {
    let fixture = Fixture::new();
    let root = fixture.path("source");
    write_artifact(&root, Written::default());
    let artifact = fixture.materialize(vec![source(&root, PACKAGED)]).await.unwrap();
    std::fs::write(artifact.apk_path(), "tampered").unwrap();
    let error = fixture.materialize(vec![source(&root, PACKAGED)]).await.unwrap_err();
    assert_eq!(error.diagnostic().code, "android_runner_artifact_cache_integrity_failed");
}

#[tokio::test]
async fn a_development_apk_older_than_a_runner_source_is_stale_and_never_installed() {
    let fixture = Fixture::new();
    let project = fixture.path("runner-project");
    let artifacts = project.join("app/build/trail-artifacts");
    write_artifact(&artifacts, Written { payload: "old-apk", ..Default::default() });
    set_modified_seconds_ago(&artifacts.join("trail-runner.manifest.json"), 60);
    write_file(&project.join("app/src/main/kotlin/Runner.kt"), "changed after the last package");

    let error = fixture
        .materialize(vec![AndroidRunnerArtifactSource::new(&artifacts, DEVELOPMENT, Some(project.clone()))])
        .await
        .unwrap_err();
    assert_eq!(error.diagnostic().code, "android_runner_artifact_stale");
    let trail = error.trail_error();
    assert_eq!(trail.code, TrailErrorCode::RunnerBuildFailed);
    assert_eq!(trail.detail_value("changedInput"), Some("app/src/main/kotlin/Runner.kt"));
    assert_eq!(trail.detail_value("reason"), Some("artifact_stale"));
    assert!(trail.detail_value("remediation").unwrap().contains("packageRunnerArtifact"));
    let private = fixture.directory.path().to_str().unwrap();
    assert!(!trail.details.iter().any(|detail| detail.value.contains(private)));
}

#[tokio::test]
async fn a_development_apk_packaged_after_its_last_source_change_is_admitted() {
    let fixture = Fixture::new();
    let project = fixture.path("runner-project");
    for (relative, contents) in [("app/src/main/kotlin/Runner.kt", "source"), ("app/build.gradle.kts", "plugins {}")] {
        write_file(&project.join(relative), contents);
        set_modified_seconds_ago(&project.join(relative), 60);
    }
    let artifacts = project.join("app/build/trail-artifacts");
    write_artifact(&artifacts, Written { payload: "fresh-apk", ..Default::default() });
    let artifact = fixture
        .materialize(vec![AndroidRunnerArtifactSource::new(&artifacts, DEVELOPMENT, Some(project))])
        .await
        .unwrap();
    assert_eq!(std::fs::read(artifact.apk_path()).unwrap(), b"fresh-apk");
}

#[tokio::test]
async fn a_touched_source_with_the_same_content_is_not_stale() {
    let fixture = Fixture::new();
    let project = fixture.path("runner-project");
    let kotlin = project.join("app/src/main/kotlin/Runner.kt");
    write_file(&kotlin, "source");
    write_file(&project.join("app/build.gradle.kts"), "plugins {}");
    // Gradle hashes the sorted UTF-8 paths and contents with big-endian length prefixes.
    let generation = "sha256-fdc60ffae34bbc6fab28c835cb2f5fe0ebe6731f7d9c08b6f6b9aeb3cdf3cff8";
    let fingerprint =
        AndroidRunnerSourceFreshness::fingerprint(&AndroidRunnerSourceFreshness::input_files(&project)).unwrap();
    assert_eq!(format!("sha256-{fingerprint}"), generation);
    let artifacts = project.join("app/build/trail-artifacts");
    write_artifact(&artifacts, Written { generation: Some(generation), ..Default::default() });
    set_modified_seconds_ago(&artifacts.join("trail-runner.manifest.json"), 60);
    // A checkout or `touch`: newer time, same bytes.
    write_file(&kotlin, "source");

    let artifact = fixture
        .materialize(vec![AndroidRunnerArtifactSource::new(&artifacts, DEVELOPMENT, Some(project))])
        .await
        .unwrap();
    assert_eq!(std::fs::read(artifact.apk_path()).unwrap(), b"apk");
}

#[test]
fn hidden_files_are_not_fingerprint_inputs() {
    let fixture = Fixture::new();
    let project = fixture.path("runner-project");
    write_file(&project.join("app/src/main/.DS_Store"), "x");
    write_file(&project.join("app/src/main/Runner.kt"), "source");
    let inputs = AndroidRunnerSourceFreshness::input_files(&project);
    let relative: Vec<_> = inputs.iter().map(|input| input.relative_path.as_str()).collect();
    assert_eq!(relative, ["app/src/main/Runner.kt"]);
}

#[test]
fn the_fingerprint_matches_the_apk_built_from_this_tree() {
    let project = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../android");
    let manifest_path = project.join("app/build/trail-artifacts/trail-runner-android.manifest.json");
    // Only a tree where the Runner was packaged has something to compare with.
    let Ok(data) = std::fs::read(&manifest_path) else { return };
    let manifest: AndroidRunnerArtifactManifest = serde_json::from_slice(&data).unwrap();
    // A local build made before the sources last changed says nothing about the algorithm: the
    // product reports it stale and the fix is a rebuild.
    let built_at = std::fs::metadata(&manifest_path).and_then(|metadata| metadata.modified()).unwrap();
    if AndroidRunnerSourceFreshness::stale_input(&project, built_at, &manifest.artifact_generation).is_some() {
        return;
    }
    let fingerprint =
        AndroidRunnerSourceFreshness::fingerprint(&AndroidRunnerSourceFreshness::input_files(&project)).unwrap();
    assert_eq!(format!("sha256-{fingerprint}"), manifest.artifact_generation);
}

#[tokio::test]
async fn a_stale_development_apk_yields_to_a_usable_packaged_one_and_says_why() {
    let fixture = Fixture::new();
    let project = fixture.path("runner-project");
    let artifacts = project.join("app/build/trail-artifacts");
    write_artifact(&artifacts, Written { build_identity: "dev", payload: "dev", ..Default::default() });
    set_modified_seconds_ago(&artifacts.join("trail-runner.manifest.json"), 60);
    write_file(&project.join("build.gradle.kts"), "changed");
    let packaged = fixture.path("packaged");
    write_artifact(&packaged, Written { build_identity: "packaged", payload: "packaged", ..Default::default() });

    let artifact = fixture
        .materialize(vec![
            AndroidRunnerArtifactSource::new(&artifacts, DEVELOPMENT, Some(project.clone())),
            source(&packaged, PACKAGED),
        ])
        .await
        .unwrap();
    assert_eq!(artifact.manifest.build_identity, "packaged");
    assert_eq!(codes(&artifact.diagnostics), ["android_runner_artifact_stale"]);
}

#[test]
fn an_artifact_failure_keeps_its_safe_diagnostic_at_the_trail_boundary() {
    let error = AndroidRunnerArtifactError::NoUsableArtifact {
        diagnostic: SafeDiagnostic::new(
            "android_runner_artifact_unavailable",
            "No usable Android Runner artifact was found.",
            vec![DiagnosticField::new("sourceCount", "2")],
        ),
        rejected: Vec::new(),
    }
    .trail_error();
    assert_eq!(error.code, TrailErrorCode::RunnerBuildFailed);
    assert!(!error.retryable);
    assert_eq!(error.message, "No usable Android Runner artifact was found.");
    assert_eq!(error.details.len(), 1);
    assert_eq!(error.detail_value("sourceCount"), Some("2"));
}
