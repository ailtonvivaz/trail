//! `traild` from start to stop in process, on a data folder of its own: it publishes its registry
//! and token once listening, answers with them, and removes both when it stops.
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use time::OffsetDateTime;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use trail_api::ProtocolVersion;
use trail_daemon::boot::{DaemonComposer, TrailDaemonBootstrap, TrailDaemonRunFailure};
use trail_daemon::infrastructure::{DaemonRegistry, DaemonRegistryStore, DaemonStatePaths, DaemonTokenStore};
use trail_host::{DaemonInfrastructureError, DirectoryWatch, SystemDaemonProcessIdentityReader, current_process_id};

use crate::support;

/// The daemon with no platform, so nothing here reaches a device or a platform tool.
fn bare_composer() -> DaemonComposer {
    Box::new(|resources, clock| {
        Box::pin(async move {
            Ok(support::bare_composition(&resources.daemon_boot_id, &resources.configuration.data_directory, clock)
                .await)
        })
    })
}

fn nearest_existing_ancestor(path: &Path) -> PathBuf {
    let mut ancestor = path.to_path_buf();
    while !ancestor.exists() {
        ancestor = ancestor.parent().unwrap().to_path_buf();
    }
    ancestor
}

/// Waits for `path` to appear, watching the folders on its way instead of polling.
async fn wait_for(path: &Path) {
    loop {
        if path.exists() {
            return;
        }
        let watched = nearest_existing_ancestor(path);
        let mut watch = DirectoryWatch::start(&watched).unwrap();
        if path.exists() || nearest_existing_ancestor(path) != watched {
            continue;
        }
        tokio::time::timeout(Duration::from_secs(10), watch.next())
            .await
            .unwrap_or_else(|_| panic!("{} did not appear", path.display()))
            .unwrap();
    }
}

async fn send(registry: &DaemonRegistry, token: &str, method: &str, path: &str) -> String {
    let port: u16 = registry.canonical_host.rsplit(':').next().unwrap().parse().unwrap();
    let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    let body = if method == "POST" { "X-Trail-Shutdown-Intent: stop\r\nContent-Length: 0\r\n" } else { "" };
    let request = format!(
        "{method} {path} HTTP/1.1\r\nHost: {}\r\nAuthorization: Bearer {token}\r\nX-Trail-Protocol-Version: 0.11\r\n{body}Connection: close\r\n\r\n",
        registry.canonical_host
    );
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut response = String::new();
    tokio::time::timeout(Duration::from_secs(10), stream.read_to_string(&mut response)).await.unwrap().unwrap();
    response
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn traild_publishes_its_registry_answers_and_cleans_up_when_asked_to_stop() {
    let home = tempfile::tempdir().unwrap();
    let environment = HashMap::from([("TRAIL_HOME".to_owned(), home.path().display().to_string())]);
    let daemon = tokio::spawn(async move { TrailDaemonBootstrap::run_with(&[], &environment, bare_composer()).await });

    let paths = DaemonStatePaths::new(home.path());
    wait_for(&paths.registry_path()).await;
    let registry = DaemonRegistryStore::new(paths.clone()).read().unwrap();
    assert_eq!(registry.pid, i32::try_from(std::process::id()).unwrap());
    assert_eq!(registry.base_url, format!("http://{}", registry.canonical_host));
    assert!(registry.canonical_host.starts_with("127.0.0.1:"));
    assert_eq!(registry.product_version.as_deref(), Some(env!("CARGO_PKG_VERSION")));
    let token_path = paths.token_path_for_relative(&registry.token_relative_path).unwrap();
    let token = DaemonTokenStore::new(token_path.clone()).read().unwrap();

    let health = send(&registry, token.raw_value(), "GET", "/v0/health").await;
    assert!(health.starts_with("HTTP/1.1 200 OK\r\n"), "{health}");
    assert!(health.contains(&format!("\"daemonBootId\" : \"{}\"", registry.daemon_boot_id)), "{health}");

    let shutdown = send(&registry, token.raw_value(), "POST", "/v0/daemon/shutdown").await;
    assert!(shutdown.starts_with("HTTP/1.1 202 Accepted\r\n"), "{shutdown}");
    tokio::time::timeout(Duration::from_secs(10), daemon).await.unwrap().unwrap().unwrap();
    assert!(!paths.registry_path().exists());
    assert!(!token_path.exists());

    let again = TrailDaemonBootstrap::run_with(&["--port".to_owned()], &HashMap::new(), bare_composer()).await;
    assert_eq!(
        again.unwrap_err(),
        TrailDaemonRunFailure::Infrastructure(DaemonInfrastructureError::invalid_state(
            "traild_does_not_accept_arguments"
        ))
    );
}

fn environment(home: &Path) -> HashMap<String, String> {
    HashMap::from([("TRAIL_HOME".to_owned(), home.display().to_string())])
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_manual_start_beside_a_live_daemon_fails_and_leaves_its_files_alone() {
    let home = tempfile::tempdir().unwrap();
    let paths = DaemonStatePaths::new(home.path());
    let boot_id = "0f9a1c7e-3b5d-4e2a-9c8b-7d6e5f4a3b2c";
    let token_path = paths.token_path(boot_id).unwrap();
    DaemonTokenStore::new(token_path.clone()).create_per_boot_token().unwrap();
    let now = OffsetDateTime::now_utc().replace_nanosecond(0).unwrap();
    let live = DaemonRegistry::new(
        ProtocolVersion::CURRENT.into(),
        current_process_id(),
        SystemDaemonProcessIdentityReader.current().unwrap(),
        boot_id,
        "http://127.0.0.1:49152",
        "127.0.0.1:49152",
        paths.token_relative_path(boot_id).unwrap(),
        now,
        now,
    );
    DaemonRegistryStore::new(paths.clone()).write(&live).unwrap();

    let outcome = TrailDaemonBootstrap::run_with(&[], &environment(home.path()), bare_composer()).await;
    assert_eq!(
        outcome.unwrap_err(),
        TrailDaemonRunFailure::Infrastructure(DaemonInfrastructureError::invalid_state("daemon_already_running"))
    );
    assert_eq!(DaemonRegistryStore::new(paths).read().unwrap(), live);
    assert!(token_path.exists());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unreadable_registry_fails_a_manual_start_and_is_kept() {
    let home = tempfile::tempdir().unwrap();
    let paths = DaemonStatePaths::new(home.path());
    let token_path = paths.token_path("0f9a1c7e-3b5d-4e2a-9c8b-7d6e5f4a3b2c").unwrap();
    // A token write makes the runtime folder as the daemon makes it; the registry is then damaged.
    DaemonTokenStore::new(token_path).create_per_boot_token().unwrap();
    trail_host::DaemonSecureFile::write_atomically(b"{not json", &paths.registry_path()).unwrap();

    let outcome = TrailDaemonBootstrap::run_with(&[], &environment(home.path()), bare_composer()).await;
    match outcome.unwrap_err() {
        TrailDaemonRunFailure::Infrastructure(DaemonInfrastructureError::InvalidRegistry(reason)) => {
            assert!(reason.starts_with("json_decode_failed_"), "{reason}");
        }
        other => panic!("expected an unreadable registry, got {other:?}"),
    }
    assert_eq!(std::fs::read(paths.registry_path()).unwrap(), b"{not json");
}
