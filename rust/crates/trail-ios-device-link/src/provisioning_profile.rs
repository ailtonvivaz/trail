use std::time::SystemTime;

use trail_application::ApplicationDistribution;

/// A provisioning profile read from `embedded.mobileprovision` (host side) or from the device's
/// `misagent`. Only the fields Trail decides on; the profile is never re-signed or modified.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ProvisioningProfile {
    pub name: String,
    pub uuid: String,
    pub team_identifier: Option<String>,
    pub application_identifier: Option<String>,
    pub creation_date: Option<SystemTime>,
    pub expiration_date: SystemTime,
    /// UDIDs a development or ad hoc profile covers; `None` when the profile carries no list.
    pub provisioned_devices: Option<Vec<String>>,
    /// Enterprise profiles run on any device.
    pub provisions_all_devices: bool,
    /// `get-task-allow`: the app is debuggable, so the device's file service opens its container.
    pub get_task_allow: bool,
}

impl ProvisioningProfile {
    /// The required fields, with everything else unreported.
    pub fn new(name: impl Into<String>, uuid: impl Into<String>, expiration_date: SystemTime) -> Self {
        Self {
            name: name.into(),
            uuid: uuid.into(),
            team_identifier: None,
            application_identifier: None,
            creation_date: None,
            expiration_date,
            provisioned_devices: None,
            provisions_all_devices: false,
            get_task_allow: false,
        }
    }

    /// How the profile says the build is distributed.
    pub fn distribution(&self) -> ApplicationDistribution {
        if self.provisions_all_devices {
            return ApplicationDistribution::Enterprise;
        }
        match (&self.provisioned_devices, self.get_task_allow) {
            (Some(_), true) => ApplicationDistribution::Development,
            (Some(_), false) => ApplicationDistribution::AdHoc,
            (None, _) => ApplicationDistribution::Store,
        }
    }

    /// Whether the profile lets the device with this UDID run the app. UDIDs compare without dashes,
    /// case-insensitive.
    pub fn covers(&self, udid: &str) -> bool {
        if self.provisions_all_devices {
            return true;
        }
        let normalized = |udid: &str| udid.replace('-', "").to_lowercase();
        let wanted = normalized(udid);
        self.provisioned_devices.iter().flatten().any(|device| normalized(device) == wanted)
    }

    pub fn has_expired(&self, now: SystemTime) -> bool {
        self.expiration_date <= now
    }

    /// Seconds left (negative once expired).
    pub fn remaining(&self, now: SystemTime) -> f64 {
        match self.expiration_date.duration_since(now) {
            Ok(left) => left.as_secs_f64(),
            Err(past) => -past.duration().as_secs_f64(),
        }
    }
}
