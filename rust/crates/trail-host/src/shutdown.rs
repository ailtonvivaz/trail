//! Shutdown requests from the operating system: Ctrl-C everywhere, SIGTERM/SIGHUP on Unix,
//! Ctrl-Break on Windows.

/// Resolves when the host asks the process to stop, with the name of the signal.
pub async fn requested() -> &'static str {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let (mut term, mut hup) = match (signal(SignalKind::terminate()), signal(SignalKind::hangup())) {
            (Ok(t), Ok(h)) => (t, h),
            _ => {
                tracing::debug!("signal handlers unavailable; only Ctrl-C stops the daemon");
                if let Err(error) = tokio::signal::ctrl_c().await {
                    tracing::debug!(%error, "Ctrl-C handler failed");
                    std::future::pending::<()>().await;
                }
                return "SIGINT";
            }
        };
        tokio::select! {
            _ = term.recv() => "SIGTERM",
            _ = hup.recv() => "SIGHUP",
            result = tokio::signal::ctrl_c() => {
                if let Err(error) = result { tracing::debug!(%error, "Ctrl-C handler failed"); }
                "SIGINT"
            }
        }
    }
    #[cfg(windows)]
    {
        let mut brk = match tokio::signal::windows::ctrl_break() {
            Ok(b) => b,
            Err(error) => {
                tracing::debug!(%error, "Ctrl-Break handler unavailable");
                if let Err(error) = tokio::signal::ctrl_c().await { tracing::debug!(%error, "Ctrl-C handler failed"); }
                return "CTRL_C";
            }
        };
        tokio::select! {
            _ = brk.recv() => "CTRL_BREAK",
            result = tokio::signal::ctrl_c() => {
                if let Err(error) = result { tracing::debug!(%error, "Ctrl-C handler failed"); }
                "CTRL_C"
            }
        }
    }
}
