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
}

fn target(output: &str, app: &str) -> TrailResult<u32> {
    let mut lines = output.lines();
    let uid = lines.next().and_then(|s| s.trim().parse::<u32>().ok()).filter(|uid| *uid >= 10000).ok_or_else(|| {
        unavailable("android_app_not_debuggable", "Install a debuggable build of the selected app and open it.")
    })?;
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
            target(&result.standard_output, app)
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
        let mut http = timeout(Duration::from_secs(3), http::Inspector::attach(&mut vm))
            .await
            .map_err(|_| failure())?
            .map_err(|_| failure())?;
        Ok(Box::pin(async move {
            loop {
                let event = match vm.next().await {
                    Ok(event) => event,
                    Err(error) => {
                        LOG.debug(
                            "Android network debugger disconnected",
                            &[("kind", trail_logging::LogValue::private(error.kind().to_string()))],
                        );
                        break;
                    }
                };
                match timeout(Duration::from_secs(2), http.inspect(&mut vm, event, &offer)).await {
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
        assert_eq!(target("", app).unwrap_err().detail_value("reason"), Some("android_app_not_debuggable"));
        for other in [
            "10124 23 com.example.app",
            "10123 23 com.example.other",
            "10123 23 com.example.app:service",
            "10123 1 com.example.app\n10123 2 com.example.app",
        ] {
            assert!(target(&format!("10123\n{other}"), app).is_err());
        }
        assert_eq!(
            target("10123\nUID PID NAME\n10123 23 com.example.app\n10124 24 com.example.other", app).unwrap(),
            23
        );
    }
}
