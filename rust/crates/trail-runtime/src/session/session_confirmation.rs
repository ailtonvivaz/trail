//! Effects a Session runs only once the person confirmed them.

use serde::{Deserialize, Serialize};
use trail_base::{TrailError, TrailErrorCode};

/// An effect a Session runs only once the person confirmed it. The raw value is stable wire: CLI,
/// MCP and Desktop show it, and the Desktop maps it to its own localized text.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct ConfirmableEffect {
    pub raw_value: std::borrow::Cow<'static, str>,
}

impl ConfirmableEffect {
    const fn known(raw_value: &'static str) -> Self {
        Self { raw_value: std::borrow::Cow::Borrowed(raw_value) }
    }

    pub fn new(raw_value: impl Into<String>) -> Self {
        Self { raw_value: std::borrow::Cow::Owned(raw_value.into()) }
    }

    pub const DEVICE_RESTART: Self = Self::known("device.restart");
    pub const APPLICATION_UNINSTALL: Self = Self::known("application.uninstall");
    pub const APPLICATION_RESET: Self = Self::known("application.reset");
    pub const LOCATION_SIMULATE: Self = Self::known("location.simulate");
    pub const CLIPBOARD_WRITE: Self = Self::known("clipboard.write");
    pub const ACCESSIBILITY_SETTINGS_CHANGE: Self = Self::known("accessibility.settings.change");
    pub const SCREEN_READER_TOGGLE: Self = Self::known("screenReader.toggle");
    pub const ACCESSIBILITY_SERVICE_RESTART: Self = Self::known("accessibility.service.restart");
    pub const NETWORK_PROXY_ROUTE: Self = Self::known("network.proxy.route");
    /// Android uses it.
    pub const DEVICE_STAY_AWAKE: Self = Self::known("device.stayAwake");
    /// Restarts the adb server every program on this computer shares (host-level, no Session).
    /// Asked on every call.
    pub const ADB_SERVER_RESTART: Self = Self::known("adb.server.restart");
    /// Android uses it.
    pub const RUNNER_INSTALL: Self = Self::known("runner.install");
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ConfirmationScope {
    /// Confirmed once, it holds for that effect and subject until the Session ends. A new Session
    /// asks again.
    Session,
    /// Asked on every call (restart).
    EveryCall,
}

impl ConfirmationScope {
    pub const ALL: [Self; 2] = [Self::Session, Self::EveryCall];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Session => "session",
            Self::EveryCall => "everyCall",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ConfirmationRequest {
    pub effect: ConfirmableEffect,
    pub scope: ConfirmationScope,
    /// What a yes covers when the effect alone does not say it: the application whose data goes. A
    /// yes about one is not a yes about another. `None` when the effect is on the device itself.
    pub subject: Option<String>,
    /// English, for the agent and the CLI: what happens, in full ("Uninstalls com.x from this
    /// iPhone…").
    pub summary: String,
}

impl ConfirmationRequest {
    /// Asked once per Session; set `scope` for one asked on every call.
    pub fn new(effect: ConfirmableEffect, summary: impl Into<String>) -> Self {
        Self { effect, scope: ConfirmationScope::Session, subject: None, summary: summary.into() }
    }

    /// The same request about one application.
    pub fn about(mut self, application_id: impl Into<String>) -> Self {
        self.subject = Some(application_id.into());
        self
    }

    /// `confirmation_required` with details `effect`, `scope`, `summary`. Nothing ran.
    pub fn required_error(&self) -> TrailError {
        TrailError::new(TrailErrorCode::ConfirmationRequired, format!("Confirmation is required: {}", self.summary))
            .detail("effect", &*self.effect.raw_value)
            .detail("scope", self.scope.as_str())
            .detail("summary", self.summary.as_str())
    }
}
