//! The routes whose work belongs to the caller: when the caller's connection closes, the work stops
//! with it. Every other route runs to completion whatever the connection does.

pub struct DaemonCallerCancellationMiddleware;

impl DaemonCallerCancellationMiddleware {
    pub const CALLER_SCOPED_PATHS: &'static [&'static str] =
        &["/v0/synchronization-waits", "/v0/full-page-screenshots"];

    pub fn is_caller_scoped(method: &str, path: &str) -> bool {
        method == "POST" && Self::CALLER_SCOPED_PATHS.contains(&path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn waits_and_scrolling_screenshots_belong_to_their_caller() {
        assert!(DaemonCallerCancellationMiddleware::is_caller_scoped("POST", "/v0/full-page-screenshots"));
        assert!(DaemonCallerCancellationMiddleware::is_caller_scoped("POST", "/v0/synchronization-waits"));
        assert!(!DaemonCallerCancellationMiddleware::is_caller_scoped("GET", "/v0/synchronization-waits"));
        assert!(!DaemonCallerCancellationMiddleware::is_caller_scoped("POST", "/v0/synchronization-waits/"));
        assert!(!DaemonCallerCancellationMiddleware::is_caller_scoped("POST", "/v0/health"));
    }
}
