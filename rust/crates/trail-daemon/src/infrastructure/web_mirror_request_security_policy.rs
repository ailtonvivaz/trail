//! What the web mirror's listener admits.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

/// Which requests the mirror page's listener answers. It has no token: whoever reaches this
/// computer's loopback address may open the page. What it keeps out is the rest of the web: another
/// name for the address (`Host`), another site's page (`Origin`, which every browser sends on a
/// `POST` and on a WebSocket upgrade), and every operation the mirror does not use.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebMirrorRequestSecurityPolicy {
    expected_host: String,
    expected_origin: String,
}

impl WebMirrorRequestSecurityPolicy {
    pub const READ_OPERATIONS: &'static [&'static str] = &["getHealth", "listDevices"];

    /// Asked with `POST`, so each needs the page's own origin.
    pub const PAGE_OPERATIONS: &'static [&'static str] = &[
        "startDevice",
        "stopDevice",
        "restartDevice",
        "useDevice",
        "releaseDevice",
        "takeOverDevice",
        "releaseDeviceControl",
        // Ends the Scenario that runs on the device, as Take Over ends an agent's control.
        "cancelScenarioRun",
        "resolveDeviceFrame",
        "readDeviceFrameAsset",
        "setDeviceRotationLock",
        "changeDeviceFold",
        "startCapture",
        "stopCapture",
        "exportCapture",
        // The keys a text field cannot hold: Return, Delete, Tab, Escape and the arrows.
        "performInputAction",
    ];

    pub const WEB_SOCKET_PATHS: &'static [&'static str] = &["/v0/observations", "/v0/screen-streams"];

    pub const OBSERVATION_TOPICS: &'static [&'static str] =
        &["devices", "deviceDrivers", "deviceArt", "screenGeometry", "rotationLock", "fold", "captures", "scenarioRun"];

    pub fn new(port: u16) -> Self {
        let expected_host = format!("127.0.0.1:{port}");
        let expected_origin = format!("http://{expected_host}");
        Self { expected_host, expected_origin }
    }

    /// The request names this listener's address.
    pub fn is_own_host(&self, host: Option<&str>) -> bool {
        host == Some(self.expected_host.as_str())
    }

    /// `operation_id` names a REST operation; without one, `path` is the WebSocket upgrade's.
    pub fn validate(
        &self,
        host: Option<&str>,
        origin: Option<&str>,
        operation_id: Option<&str>,
        path: &str,
    ) -> TrailResult<()> {
        if !self.is_own_host(host) {
            return Err(Self::forbidden("web_mirror_host_forbidden"));
        }
        let own_origin = origin == Some(self.expected_origin.as_str());
        let reads = operation_id.is_some_and(|operation| Self::READ_OPERATIONS.contains(&operation));
        if !own_origin && (origin.is_some() || !reads) {
            return Err(Self::forbidden("web_mirror_origin_forbidden"));
        }
        let allowed = match operation_id {
            Some(operation) => reads || Self::PAGE_OPERATIONS.contains(&operation),
            None => Self::WEB_SOCKET_PATHS.contains(&path.split('?').next().unwrap_or_default()),
        };
        if allowed { Ok(()) } else { Err(Self::forbidden("web_mirror_operation_forbidden")) }
    }

    fn forbidden(reason: &str) -> TrailError {
        TrailError::new(TrailErrorCode::Forbidden, "The request is not allowed.").detail("reason", reason)
    }
}
