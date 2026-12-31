//! Debugger access belongs to one running application in one Android session.
//! Never change the device proxy, launch a process, or persist a debugger setting.

mod http;
mod jdwp;

use super::LOG;
use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};
use jdwp::Debugger;
use std::time::Duration;
use tokio::time::timeout;
use trail_android::{AndroidApplicationParser, AndroidShell};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_network::NetworkProxyEventOffer;
use trail_tools::ToolSessionContext;

fn unavailable(reason: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
        .detail("capability", "network")
        .detail("reason", reason)
        .retryable(matches!(reason, "android_debug_process_unavailable" | "android_debugger_unavailable"))
}

fn lookup_failure() -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "Could not read the Android app process list. Check the device connection and retry.",
    )
    .retryable(true)
}

fn resolve_target(success: bool, output: &str, stderr: &str, app: &str) -> TrailResult<u32> {
    if !success {
        if stderr.lines().any(|line| line.starts_with("run-as:") && line.contains("not debuggable")) {
            return Err(unavailable(
                "android_app_not_debuggable",
                "Install a debuggable build of the selected app and open it.",
            ));
        }
        return Err(lookup_failure());
    }
    target(output, app)
}

fn target(output: &str, app: &str) -> TrailResult<u32> {
    let mut lines = output.lines();
    let uid = lines
        .next()
        .and_then(|s| s.trim().parse::<u32>().ok())
        .filter(|uid| *uid >= 10000)
        .ok_or_else(lookup_failure)?;
    if !lines.next().is_some_and(|line| line.split_whitespace().eq(["UID", "PID", "NAME"])) {
        return Err(lookup_failure());
    }
    let mut matches = lines.filter_map(|line| {
        let mut fields = line.split_whitespace();
        let owner = fields.next()?.parse::<u32>().ok()?;
        let pid = fields.next()?.parse::<u32>().ok()?;
        (owner == uid && pid > 0 && fields.next()? == app && fields.next().is_none()).then_some(pid)
    });
    match (matches.next(), matches.next()) {
        (Some(pid), None) => Ok(pid),
        _ => Err(unavailable(
            "android_debug_process_unavailable",
            "Open the selected app and start network inspection again.",
        )),
    }
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    pub(crate) async fn observe_http(
        &self,
        app: &str,
        offer: NetworkProxyEventOffer,
        context: &ToolSessionContext,
    ) -> TrailResult<trail_tools::DebugTrafficReader> {
        self.validate(context)?;
        if !AndroidApplicationParser::is_valid_application_id(app) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Select an Android package to inspect."));
        }
        let instance = self.require_instance(context).await?;
        let command = format!("run-as {} id -u && ps -A -o UID,PID,NAME", AndroidShell::quote(app));
        let resolve = || async {
            let result = self
                .run_environment_adb(
                    vec!["-s".into(), instance.serial.clone(), "shell".into(), command.clone()],
                    "network.debug",
                    context,
                    256 * 1024,
                    false,
                )
                .await?;
            resolve_target(result.termination.succeeded(), &result.standard_output, &result.standard_error, app)
        };
        let pid = resolve().await?;
        let failure = || {
            unavailable(
                "android_debugger_unavailable",
                "Close any other debugger and retry with a running debug build that uses HttpURLConnection.",
            )
        };
        let mut vm = timeout(Duration::from_secs(3), Debugger::connect(&instance.serial, pid))
            .await
            .map_err(|_| failure())?
            .map_err(|_| failure())?;
        self.confirm_instance(&instance, context).await?;
        if resolve().await? != pid {
            return Err(failure());
        }
        let mut http = timeout(Duration::from_secs(3), http::Inspector::attach(&mut vm, offer))
            .await
            .map_err(|_| failure())?
            .map_err(|_| failure())?;
        Ok(Box::pin(async move {
            loop {
                let event = match http.next(&mut vm).await {
                    Ok(event) => event,
                    Err(error) => {
                        LOG.debug(
                            "Android network debugger disconnected",
                            &[("kind", trail_logging::LogValue::private(error.kind().to_string()))],
                        );
                        break;
                    }
                };
                match timeout(Duration::from_secs(2), http.inspect(&mut vm, event)).await {
                    Ok(Ok(())) => {}
                    Ok(Err(error)) => {
                        LOG.debug(
                            "Android HTTP observation failed",
                            &[("kind", trail_logging::LogValue::private(error.kind().to_string()))],
                        );
                        break;
                    }
                    Err(_) => {
                        LOG.debug("Android HTTP observation timed out", &[]);
                        break;
                    }
                }
            }
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requires_a_debuggable_package_and_one_matching_main_process() {
        let app = "com.example.app";
        assert_eq!(target("", app).unwrap_err().code, TrailErrorCode::HostTransportUnavailable);
        assert_eq!(target("10123\n", app).unwrap_err().code, TrailErrorCode::HostTransportUnavailable);
        let error = resolve_target(false, "", "adb: device offline (private)", app).unwrap_err();
        assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
        assert!(!format!("{error:?}").contains("private"));
        let refusal = resolve_target(false, "", "run-as: package not debuggable: com.example.app", app).unwrap_err();
        assert_eq!(refusal.detail_value("reason"), Some("android_app_not_debuggable"));
        assert!(!refusal.retryable);
        for other in [
            "10124 23 com.example.app",
            "10123 23 com.example.other",
            "10123 23 com.example.app:service",
            "10123 1 com.example.app\n10123 2 com.example.app",
        ] {
            let error = target(&format!("10123\nUID PID NAME\n{other}"), app).unwrap_err();
            assert_eq!(error.detail_value("reason"), Some("android_debug_process_unavailable"));
            assert!(error.retryable);
        }
        assert_eq!(
            target("10123\nUID PID NAME\n10123 23 com.example.app\n10124 24 com.example.other", app).unwrap(),
            23
        );
    }
}
