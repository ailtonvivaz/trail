//! Which guest features an action needs to mean anything.

use std::collections::{HashMap, HashSet};
use std::fmt;

use serde::{Deserialize, Serialize};

use crate::SimulatorFeatureId;

/// Something Trail does to a device that may need a guest feature to be running.
///
/// The identifier is what a person sees in the explanation and in the remediation, so it reads like
/// the thing they asked for rather than like a function name.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct SimulatorAction {
    pub raw_value: String,
}

impl SimulatorAction {
    /// Opening a universal link: an `https` URL that an app may claim.
    pub const OPEN_UNIVERSAL_LINK: &'static str = "open-url-https";
    /// Putting a photo or a video into the guest's library.
    pub const ADD_MEDIA: &'static str = "add-media";

    pub fn new(raw_value: impl Into<String>) -> Self {
        Self {
            raw_value: raw_value.into(),
        }
    }

    pub fn open_universal_link() -> Self {
        Self::new(Self::OPEN_UNIVERSAL_LINK)
    }

    pub fn add_media() -> Self {
        Self::new(Self::ADD_MEDIA)
    }

    /// Granting or revoking one privacy permission. The service is the vocabulary the Permissions
    /// inspector already uses (`photos`, `contacts`, `tracking`…).
    pub fn permission(service: &str) -> Self {
        Self::new(format!("permission:{service}"))
    }
}

impl fmt::Display for SimulatorAction {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.raw_value)
    }
}

/// This is the product's own knowledge, in one place, so the CLI, the MCP and the Desktop refuse and
/// explain identically. It only ever leads to a question: Trail detects, explains and offers, and
/// never turns a service back on by itself.
#[derive(Debug, Clone, Default)]
pub struct SimulatorFeatureRequirementMap {
    requirements: HashMap<SimulatorAction, Vec<SimulatorFeatureId>>,
}

impl SimulatorFeatureRequirementMap {
    pub fn new(requirements: HashMap<SimulatorAction, Vec<SimulatorFeatureId>>) -> Self {
        Self { requirements }
    }

    pub fn features(&self, action: &SimulatorAction) -> &[SimulatorFeatureId] {
        self.requirements.get(action).map_or(&[], Vec::as_slice)
    }

    pub fn actions(&self) -> HashSet<SimulatorAction> {
        self.requirements.keys().cloned().collect()
    }

    /// What Trail knows today.
    ///
    /// A permission is here because granting it still writes to TCC and still reports success while
    /// the service behind it is gone: the app under test then fails as if it had a bug, which is the
    /// exact failure this feature exists to prevent.
    pub fn standard() -> Self {
        let permission = SimulatorAction::permission;
        let entries = [
            (SimulatorAction::open_universal_link(), "universal-links"),
            (SimulatorAction::add_media(), "photos-library"),
            (permission("photos"), "photos-library"),
            (permission("media-library"), "photos-library"),
            (permission("contacts"), "contacts"),
            (permission("calendar"), "calendar-reminders"),
            (permission("reminders"), "calendar-reminders"),
            (permission("health"), "health-home-fitness"),
            (permission("tracking"), "tracking-transparency"),
            (permission("siri"), "siri-intelligence"),
            (permission("speech-recognition"), "siri-intelligence"),
        ];
        Self::new(
            entries
                .into_iter()
                .map(|(action, feature)| (action, vec![SimulatorFeatureId::new(feature)]))
                .collect(),
        )
    }
}
