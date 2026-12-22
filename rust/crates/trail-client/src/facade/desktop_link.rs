//! The `trail://` links Trail Desktop answers, and how one is opened.

use std::path::Path;

use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

pub struct TrailDesktopLink;

impl TrailDesktopLink {
    pub const SCHEME: &'static str = "trail";

    pub fn pairing(id: &str) -> String {
        format!("{}://pairing?id={}", Self::SCHEME, query_value(id))
    }

    pub fn device(id: &str) -> String {
        format!("{}://device?id={}", Self::SCHEME, query_value(id))
    }

    pub fn update_install(token: &str) -> String {
        format!("{}://update?install=1&token={}", Self::SCHEME, query_value(token))
    }

    /// Hands the link to the system, which opens it in `application` or in whoever registered it.
    #[cfg(target_os = "macos")]
    pub fn open(url: &str, application: Option<&Path>) -> TrailClientResult<()> {
        use std::process::{Command, Stdio};

        let mut command = Command::new("/usr/bin/open");
        if let Some(application) = application {
            command.arg("-a").arg(application);
        }
        let status = command.arg(url).stdout(Stdio::null()).stderr(Stdio::null()).status();
        match status {
            Ok(status) if status.success() => Ok(()),
            _ => Err(TrailClientError::new(
                TrailClientErrorCode::CapabilityUnavailable,
                "Trail Desktop could not be opened.",
            )),
        }
    }

    #[cfg(not(target_os = "macos"))]
    pub fn open(_url: &str, _application: Option<&Path>) -> TrailClientResult<()> {
        Err(TrailClientError::new(
            TrailClientErrorCode::CapabilityUnavailable,
            "Trail Desktop is available on macOS only.",
        ))
    }
}

/// A query value with everything a query does not allow, and the two separators, percent-encoded.
fn query_value(value: &str) -> String {
    let allowed = |byte: u8| byte.is_ascii_alphanumeric() || b"-._~!$'()*+,;:@/?".contains(&byte);
    value
        .bytes()
        .map(|byte| if allowed(byte) { char::from(byte).to_string() } else { format!("%{byte:02X}") })
        .collect()
}
