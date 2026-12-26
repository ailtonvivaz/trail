use std::time::{Duration, SystemTime};

use time::OffsetDateTime;
use time::macros::format_description;
use trail_device::{DiagnosticField, PhysicalDeviceDiagnostic, SafeDiagnostic};
use trail_logging::{Area, LogValue, Logger};

use crate::provisioning_profile::ProvisioningProfile;

static LOG: Logger = Logger::new(Area::Ios, "provisioning");

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ProfileExpiryStatus {
    Valid,
    Expiring { remaining: Duration },
    Expired,
}

/// When a profile is "expiring" for the doctor and the device diagnostic. Free accounts last 7 days.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ProfileExpiryPolicy {
    pub warn_within: Duration,
}

impl Default for ProfileExpiryPolicy {
    fn default() -> Self {
        Self::DEFAULT
    }
}

impl ProfileExpiryPolicy {
    pub const DEFAULT: Self = Self { warn_within: Duration::from_secs(2 * 24 * 3600) };

    pub fn new(warn_within: Duration) -> Self {
        Self { warn_within }
    }

    pub fn status(&self, profile: &ProvisioningProfile, now: SystemTime) -> ProfileExpiryStatus {
        match profile.expiration_date.duration_since(now) {
            Ok(remaining) if remaining.is_zero() => ProfileExpiryStatus::Expired,
            Ok(remaining) if remaining <= self.warn_within => ProfileExpiryStatus::Expiring { remaining },
            Ok(_) => ProfileExpiryStatus::Valid,
            Err(_) => ProfileExpiryStatus::Expired,
        }
    }

    /// The diagnostic for a profile, `None` when it is valid.
    pub fn diagnostic(&self, profile: &ProvisioningProfile, now: SystemTime) -> Option<SafeDiagnostic> {
        let status = self.status(profile, now);
        if status == ProfileExpiryStatus::Valid {
            return None;
        }
        let mut fields = vec![
            DiagnosticField::new("profileName", profile.name.clone()),
            DiagnosticField::new("expiresAt", iso8601(profile.expiration_date)),
        ];
        match status {
            ProfileExpiryStatus::Expiring { remaining } => {
                fields.push(DiagnosticField::new("daysRemaining", (remaining.as_secs() / 86_400).to_string()));
                Some(PhysicalDeviceDiagnostic::ProfileExpiring.diagnostic_with_fields(fields))
            }
            _ => Some(PhysicalDeviceDiagnostic::ProfileExpired.diagnostic_with_fields(fields)),
        }
    }

    /// The worst diagnostic among the profiles that cover `udid` and sign development builds
    /// (`misagent` lists every profile on the device, including other teams' and long-valid ones).
    /// `None` when none covers it or when at least one covering profile is valid and far from expiry.
    pub fn device_diagnostic(
        &self,
        profiles: &[ProvisioningProfile],
        udid: &str,
        now: SystemTime,
    ) -> Option<SafeDiagnostic> {
        let covering: Vec<&ProvisioningProfile> =
            profiles.iter().filter(|profile| profile.get_task_allow && profile.covers(udid)).collect();
        if covering.iter().any(|profile| self.status(profile, now) == ProfileExpiryStatus::Valid) {
            return None;
        }
        // Every covering profile is expiring or expired: report the one that lasts longest.
        let best = covering.into_iter().max_by_key(|profile| profile.expiration_date)?;
        self.diagnostic(best, now)
    }
}

fn iso8601(date: SystemTime) -> String {
    OffsetDateTime::from(date)
        .format(format_description!("[year]-[month]-[day]T[hour]:[minute]:[second]Z"))
        .unwrap_or_else(|error| {
            LOG.debug("profile date not formatted", &[("error", LogValue::error(&error))]);
            String::new()
        })
}
