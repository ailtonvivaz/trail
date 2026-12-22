//! `traild`: the one process that owns devices. Clients find it through the registry in the data
//! folder and talk REST + WebSocket to it on loopback.

mod adapter;
mod boot;
mod error;
mod guard;
mod observations;
mod routes;
mod selection;
mod sessions;
mod state;

use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;
use trail_host::paths::{self, TrailPaths};

fn main() -> ExitCode {
    if std::env::args_os().len() > 1 {
        eprintln!("traild does not accept arguments");
        return ExitCode::from(64);
    }
    let environment = |key: &str| std::env::var(key).ok();
    let managed = environment("TRAIL_DAEMON_MANAGED").as_deref() == Some("1");
    let home = paths::user_home().unwrap_or_default();
    let executable = std::env::current_exe().ok();
    let data_home = paths::resolve_data_home(&environment, &home, executable.as_deref(), cfg!(debug_assertions));
    let trail_paths = TrailPaths::new(data_home);
    let _log_guard = init_logging(&trail_paths);
    if managed {
        trail_host::process::become_session_leader();
    }
    let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(error) => {
            tracing::error!(%error, "async runtime could not start");
            return ExitCode::FAILURE;
        }
    };
    runtime.block_on(run(trail_paths, managed))
}

async fn run(trail_paths: TrailPaths, managed: bool) -> ExitCode {
    let mut boot = match boot::BootResources::prepare(trail_paths, managed) {
        Ok(boot) => boot,
        Err(error) => {
            tracing::error!(%error, "daemon could not prepare its runtime folder");
            eprintln!("traild: {error}");
            return ExitCode::FAILURE;
        }
    };
    let adapters = adapters(&boot);
    let state = state::AppState::new(boot.boot_id.clone(), boot.token.clone(), adapters);
    let listener = match tokio::net::TcpListener::bind(("127.0.0.1", 0)).await {
        Ok(listener) => listener,
        Err(error) => {
            tracing::error!(%error, "loopback listener could not bind");
            boot.cleanup();
            return ExitCode::FAILURE;
        }
    };
    let port = match listener.local_addr() {
        Ok(address) => address.port(),
        Err(error) => {
            tracing::error!(%error, "listener has no address");
            boot.cleanup();
            return ExitCode::FAILURE;
        }
    };
    state.set_port(port);
    let app = routes::router(state.clone());
    let serve_state = state.clone();
    let server = tokio::spawn(async move {
        axum::serve(listener, app)
            .with_graceful_shutdown(async move { serve_state.shutdown_requested().await })
            .await
    });
    if let Err(error) = boot.publish_ready(port) {
        tracing::error!(%error, "registry could not be published");
        state.begin_shutdown();
    } else {
        tracing::info!(port, boot = %boot.boot_id, "traild ready");
    }
    tokio::spawn(watch_devices(state.clone()));

    let signal_state = state.clone();
    tokio::spawn(async move {
        let first = trail_host::shutdown::requested().await;
        tracing::info!(signal = first, "shutdown requested");
        signal_state.begin_shutdown();
        let second = trail_host::shutdown::requested().await;
        tracing::warn!(signal = second, "second signal: leaving now");
        // The orderly path is stuck; the main task's cleanup will not run, so exit directly.
        std::process::exit(130);
    });

    state.shutdown_requested().await;
    // The listener finishes in-flight requests; a listener that does not stop within 10 s is
    // abandoned so the registry and credential are still cleaned up.
    match tokio::time::timeout(Duration::from_secs(10), server).await {
        Ok(Ok(Ok(()))) => {}
        Ok(Ok(Err(error))) => tracing::warn!(%error, "listener ended with an error"),
        Ok(Err(error)) => tracing::warn!(%error, "listener task failed"),
        Err(_) => tracing::warn!("listener did not stop within 10 s"),
    }
    boot.cleanup();
    tracing::info!("traild stopped");
    ExitCode::SUCCESS
}

/// The platform adapters this host can run.
fn adapters(_boot: &boot::BootResources) -> Vec<Arc<dyn adapter::DeviceAdapter>> {
    Vec::new()
}

/// Republishes the `devices` topic when the inventory changes. Polls every 2 s; the Swift daemon
/// is pushed by adb's device tracking and simulator notifications instead.
async fn watch_devices(state: state::AppState) {
    loop {
        if !state.accepting() {
            return;
        }
        routes::publish_devices(&state).await;
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
}

/// Logs to `<data>/logs/traild.log` (never the token).
fn init_logging(trail_paths: &TrailPaths) -> Option<()> {
    use tracing_subscriber::EnvFilter;
    let directory = trail_paths.logs();
    if let Err(error) = std::fs::create_dir_all(&directory) {
        eprintln!("traild: logs folder unavailable: {error}");
        return None;
    }
    let file = std::fs::OpenOptions::new().create(true).append(true).open(directory.join("traild.log")).ok()?;
    let filter = EnvFilter::try_from_env("TRAIL_LOG").unwrap_or_else(|_| EnvFilter::new("info"));
    tracing_subscriber::fmt().with_env_filter(filter).with_ansi(false).with_writer(std::sync::Mutex::new(file)).init();
    Some(())
}
