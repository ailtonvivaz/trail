//! The registry, the per-boot token and the local request policy: their shape, their files and
//! the proofs a stale cleanup needs.

use std::path::Path;

use serde_json::Value;
use time::OffsetDateTime;
use trail_api::ProtocolVersion;
use trail_daemon::infrastructure::{
    DaemonBearerToken, DaemonRegistry, DaemonRegistryStore, DaemonRequestRejection, DaemonRequestSecurityPolicy,
    DaemonStatePaths, DaemonTokenStore,
};
use trail_host::{
    DaemonInfrastructureError, DaemonInfrastructureResult, DaemonInterprocessLock, DaemonProcessIdentityLookup,
    DaemonProcessIdentityReading, DaemonProcessStartIdentity,
};

const BOOT_ID: &str = "daemon-01J4A5P9X4QJXG2FQ9Q6G7V0P3";
const TOKEN_RELATIVE_PATH: &str = "credentials/daemon-01J4A5P9X4QJXG2FQ9Q6G7V0P3.token";
const START_SECONDS: u64 = 1_722_524_400;
const START_MICROSECONDS: u64 = 125_000;
const BASE_URL: &str = "http://127.0.0.1:49152";

fn identity() -> DaemonProcessStartIdentity {
    DaemonProcessStartIdentity::darwin(42, START_SECONDS, START_MICROSECONDS)
}

fn registry(paths: &DaemonStatePaths, base_url: &str, installation_metadata: bool) -> DaemonRegistry {
    let mut registry = DaemonRegistry::new(
        ProtocolVersion::CURRENT.into(),
        42,
        identity(),
        BOOT_ID,
        base_url,
        "127.0.0.1:49152",
        paths.token_relative_path(BOOT_ID).unwrap(),
        OffsetDateTime::from_unix_timestamp(1_786_089_600).unwrap(),
        OffsetDateTime::from_unix_timestamp(1_786_089_601).unwrap(),
    );
    if installation_metadata {
        registry.product_version = Some(env!("CARGO_PKG_VERSION").to_owned());
        registry.executable = Some("/opt/trail/traild".to_owned());
    }
    registry
}

struct StubIdentityReader(Result<DaemonProcessIdentityLookup, String>);

impl DaemonProcessIdentityReading for StubIdentityReader {
    fn lookup(&self, process_id: i32) -> DaemonInfrastructureResult<DaemonProcessIdentityLookup> {
        self.0.clone().map_err(|reason| DaemonInfrastructureError::ProcessIdentityUnavailable { process_id, reason })
    }
}

#[cfg(unix)]
fn permissions(path: &Path) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).unwrap().permissions().mode() & 0o777
}

#[test]
fn registry_v1_round_trips_with_and_without_installation_metadata() {
    let root = tempfile::tempdir().unwrap();
    let paths = DaemonStatePaths::new(root.path());
    for installation_metadata in [false, true] {
        let registry = registry(&paths, BASE_URL, installation_metadata);
        let data = serde_json::to_string(&registry).unwrap();
        let fields: Value = serde_json::from_str(&data).unwrap();
        assert_eq!(fields.get("productVersion").is_some(), installation_metadata);
        assert_eq!(fields.get("executable").is_some(), installation_metadata);
        assert_eq!(serde_json::from_str::<DaemonRegistry>(&data).unwrap(), registry);
    }
}

#[test]
fn per_boot_bearer_tokens_carry_256_random_bits_and_never_describe_themselves() {
    let first = DaemonBearerToken::generate().unwrap();
    let second = DaemonBearerToken::generate().unwrap();
    assert_eq!(first.raw_value().len(), 64);
    assert!(
        first.raw_value().chars().all(|character| character.is_ascii_hexdigit() && !character.is_ascii_uppercase())
    );
    assert_ne!(first, second);
    assert_eq!(first.to_string(), "<redacted>");
    assert_eq!(format!("{first:?}"), "<redacted>");
    assert!(first.matches(first.raw_value()));
    assert!(!first.matches(second.raw_value()));
    assert!(!first.matches(&format!("{}0", first.raw_value())));
    assert!(!first.matches(&first.raw_value()[..63]));
    assert!(DaemonBearerToken::new("g".repeat(64)).is_err());
}

#[test]
fn registry_json_matches_the_versioned_contract() {
    let root = tempfile::tempdir().unwrap();
    let registry = registry(&DaemonStatePaths::new(root.path()), BASE_URL, false);
    let object: serde_json::Map<String, Value> =
        serde_json::from_str(&serde_json::to_string(&registry).unwrap()).unwrap();
    let mut keys: Vec<&str> = object.keys().map(String::as_str).collect();
    keys.sort_unstable();
    let mut expected = vec![
        "schemaVersion",
        "protocolVersion",
        "pid",
        "processStartIdentity",
        "daemonBootId",
        "baseUrl",
        "canonicalHost",
        "tokenRelativePath",
        "createdAt",
        "readyAt",
        "buildIdentity",
    ];
    expected.sort_unstable();
    assert_eq!(keys, expected);
    // Only a Mac's executables carry an identity of their own.
    let scheme = if cfg!(target_os = "macos") { "uuid:" } else { "file:" };
    assert!(object["buildIdentity"].as_str().unwrap().starts_with(scheme));
    assert_eq!(object["pid"], 42);
    assert_eq!(object["processStartIdentity"], identity().raw_value.as_str());
    assert_eq!(object["daemonBootId"], BOOT_ID);
    assert_eq!(object["tokenRelativePath"], TOKEN_RELATIVE_PATH);
}

#[cfg(unix)]
#[test]
fn token_and_registry_writes_are_atomic_and_user_only() {
    let root = tempfile::tempdir().unwrap();
    let paths = DaemonStatePaths::new(root.path());
    let token_path = paths.token_path(BOOT_ID).unwrap();
    let token = DaemonTokenStore::new(token_path.clone()).create_per_boot_token().unwrap();
    assert_eq!(DaemonTokenStore::new(token_path.clone()).read().unwrap(), token);
    let registry = registry(&paths, BASE_URL, false);
    let store = DaemonRegistryStore::new(paths.clone());
    store.write(&registry).unwrap();
    assert_eq!(store.read().unwrap(), registry);
    assert_eq!(permissions(&paths.runtime_directory()), 0o700);
    assert_eq!(permissions(&paths.credentials_directory()), 0o700);
    assert_eq!(permissions(&token_path), 0o600);
    assert_eq!(permissions(&paths.registry_path()), 0o600);
    for directory in [paths.runtime_directory(), paths.credentials_directory()] {
        let names: Vec<String> = std::fs::read_dir(directory)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert!(names.iter().all(|name| !name.ends_with(".tmp")), "{names:?}");
    }
}

#[cfg(unix)]
#[test]
fn user_readable_files_with_group_or_world_access_are_rejected() {
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    let paths = DaemonStatePaths::new(root.path());
    let token_path = paths.token_path(BOOT_ID).unwrap();
    DaemonTokenStore::new(token_path.clone()).create_per_boot_token().unwrap();
    std::fs::set_permissions(&token_path, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(DaemonTokenStore::new(token_path).read().is_err());
}

fn written_state(root: &Path) -> (DaemonStatePaths, std::path::PathBuf, DaemonRegistry) {
    let paths = DaemonStatePaths::new(root);
    let token_path = paths.token_path(BOOT_ID).unwrap();
    DaemonTokenStore::new(token_path.clone()).create_per_boot_token().unwrap();
    let registry = registry(&paths, BASE_URL, false);
    DaemonRegistryStore::new(paths.clone()).write(&registry).unwrap();
    (paths, token_path, registry)
}

#[test]
fn stale_cleanup_requires_the_startup_lock_and_two_process_identity_proofs() {
    let root = tempfile::tempdir().unwrap();
    let (paths, token_path, registry) = written_state(root.path());
    let store = DaemonRegistryStore::new(paths.clone());
    let lock = DaemonInterprocessLock::acquire(&paths.startup_lock_path()).unwrap();
    let matching =
        StubIdentityReader(Ok(DaemonProcessIdentityLookup::Running(registry.process_start_identity.clone())));
    assert!(!store.remove_stale_state_if_proven(&lock, &matching).unwrap());
    assert!(paths.registry_path().exists());
    assert!(token_path.exists());
    let reused = DaemonProcessStartIdentity::darwin(42, START_SECONDS + 1, START_MICROSECONDS);
    let reused_pid = StubIdentityReader(Ok(DaemonProcessIdentityLookup::Running(reused)));
    assert!(store.remove_stale_state_if_proven(&lock, &reused_pid).unwrap());
    assert!(!paths.registry_path().exists());
    assert!(!token_path.exists());
    lock.release().unwrap();
}

#[test]
fn stale_cleanup_without_the_startup_lock_is_refused() {
    let root = tempfile::tempdir().unwrap();
    let (paths, token_path, _) = written_state(root.path());
    let lock = DaemonInterprocessLock::acquire(&paths.daemon_lock_path()).unwrap();
    let gone = StubIdentityReader(Ok(DaemonProcessIdentityLookup::NotRunning));
    assert_eq!(
        DaemonRegistryStore::new(paths.clone()).remove_stale_state_if_proven(&lock, &gone),
        Err(DaemonInfrastructureError::invalid_state("matching_startup_lock_is_required"))
    );
    assert!(paths.registry_path().exists());
    assert!(token_path.exists());
    lock.release().unwrap();
}

#[test]
fn an_unproven_process_identity_never_removes_daemon_state() {
    let root = tempfile::tempdir().unwrap();
    let (paths, token_path, _) = written_state(root.path());
    let lock = DaemonInterprocessLock::acquire(&paths.startup_lock_path()).unwrap();
    let unproven = StubIdentityReader(Err("permission_denied".to_owned()));
    assert!(DaemonRegistryStore::new(paths.clone()).remove_stale_state_if_proven(&lock, &unproven).is_err());
    assert!(paths.registry_path().exists());
    assert!(token_path.exists());
    lock.release().unwrap();
}

#[test]
fn the_local_request_policy_requires_the_exact_host_no_origin_and_the_bearer_token() {
    let token = DaemonBearerToken::generate().unwrap();
    let authorization = format!("Bearer {}", token.raw_value());
    let policy = DaemonRequestSecurityPolicy::new("127.0.0.1:49152", token);
    assert_eq!(policy.validate(Some("127.0.0.1:49152"), None, Some(&authorization)), Ok(()));
    assert_eq!(
        policy.validate(Some("localhost:49152"), None, Some(&authorization)),
        Err(DaemonRequestRejection::ForbiddenHost)
    );
    assert_eq!(
        policy.validate(Some("127.0.0.1:49152"), Some(""), Some(&authorization)),
        Err(DaemonRequestRejection::ForbiddenOrigin)
    );
    assert_eq!(
        policy.validate(Some("127.0.0.1:49152"), None, Some("Bearer wrong")),
        Err(DaemonRequestRejection::Unauthenticated)
    );
}

#[test]
fn the_registry_rejects_an_endpoint_mismatch_and_a_token_path_escape() {
    let root = tempfile::tempdir().unwrap();
    let paths = DaemonStatePaths::new(root.path());
    let store = DaemonRegistryStore::new(paths.clone());
    assert!(store.write(&registry(&paths, "http://192.0.2.10:49152", false)).is_err());
    let mut wrong_token = registry(&paths, BASE_URL, false);
    wrong_token.token_relative_path = "credentials/other.token".to_owned();
    assert!(store.write(&wrong_token).is_err());
    assert!(paths.token_path_for_relative("credentials/../escaped.token").is_err());
}
