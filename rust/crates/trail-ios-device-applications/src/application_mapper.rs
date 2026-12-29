//! Pure mapping between the device tools' types and the Runtime's application models.

use trail_application::{
    ApplicationBuildType, ApplicationDataAccess, ApplicationDetails, ApplicationDistribution, InstalledApplication,
};
use trail_base::TrailResult;
use trail_ios_device_contracts::{IosDeviceAppDetails, IosDeviceInstalledApp};

pub struct IosDeviceApplicationMapper;

impl IosDeviceApplicationMapper {
    pub fn installed_application(app: &IosDeviceInstalledApp) -> TrailResult<InstalledApplication> {
        InstalledApplication::new(
            app.bundle_identifier.clone(),
            app.name.clone(),
            app.is_first_party,
            Some(app.path.clone()),
            app.version.clone(),
            app.bundle_version.clone(),
        )
    }

    pub fn details(
        details: &IosDeviceAppDetails,
        installed: InstalledApplication,
        include_data_size: bool,
    ) -> ApplicationDetails {
        let mut result = ApplicationDetails::new(installed);
        result.push_unavailable_reason = Some("push_requires_simulator".into());
        result.minimum_os_version = details.minimum_os_version.clone();
        result.target_sdk_version = details.platform_version.clone();
        result.xcode_version = details.xcode_version.clone();
        result.xcode_build = details.xcode_build.clone();
        // iOS cannot tell a profile build from release; `get-task-allow` is what makes a build
        // debuggable.
        result.build_type = details
            .get_task_allow
            .map(|debuggable| if debuggable { ApplicationBuildType::Debug } else { ApplicationBuildType::Release });
        result.url_schemes = details.url_schemes.clone();
        result.link_domains = details.link_domains.clone();
        result.bundle_size_bytes = details.static_disk_usage;
        result.data_size_bytes = if include_data_size { details.dynamic_disk_usage } else { None };
        result.data_access = Some(Self::data_access(details));
        result.distribution = Some(Self::distribution(details));
        result.normalized()
    }

    /// `full` for a development-signed app (`get-task-allow`: the file service opens its
    /// container), `documents` when it shares files (`UIFileSharingEnabled`,
    /// `LSSupportsOpeningDocumentsInPlace`: house arrest's `/Documents`), `none` otherwise.
    pub fn data_access(details: &IosDeviceAppDetails) -> ApplicationDataAccess {
        if details.get_task_allow == Some(true) {
            return ApplicationDataAccess::Full;
        }
        if details.file_sharing_enabled == Some(true) || details.supports_opening_documents_in_place == Some(true) {
            return ApplicationDataAccess::Documents;
        }
        ApplicationDataAccess::None
    }

    /// What the installed app's own metadata proves. An ad hoc or enterprise build cannot be told
    /// from a store one by what the device lists, so a signer that is not Apple's store signing
    /// identity stays `unknown`.
    pub fn distribution(details: &IosDeviceAppDetails) -> ApplicationDistribution {
        if details.application_type.as_deref() == Some("System") {
            return ApplicationDistribution::System;
        }
        if details.get_task_allow == Some(true) {
            return ApplicationDistribution::Development;
        }
        if details.beta_reports_active == Some(true)
            || details.signer_identity.as_deref() == Some("Apple iPhone OS Application Signing")
        {
            return ApplicationDistribution::Store;
        }
        ApplicationDistribution::Unknown
    }

    /// Whether process `executable` (the device's path or `file://` URL of the binary) lives in the
    /// app bundle at `bundle_path`. The device spells the same container as `/private/var/...` and
    /// `/var/...`.
    pub fn is_process(executable: Option<&str>, bundle_path: &str) -> bool {
        let Some(executable) = executable else { return false };
        let process = normalized(executable);
        let bundle = normalized(bundle_path);
        if bundle.is_empty() {
            return false;
        }
        process == bundle || process.starts_with(&format!("{bundle}/"))
    }
}

fn normalized(path: &str) -> String {
    let mut value = match path.strip_prefix("file://") {
        // An escape that does not decode to text leaves the path as it was.
        Some(rest) => percent_encoding::percent_decode_str(rest)
            .decode_utf8()
            .map_or_else(|_| rest.to_owned(), |decoded| decoded.into_owned()),
        None => path.to_owned(),
    };
    if value.starts_with("/private/") {
        value.drain(.."/private".len());
    }
    while value.len() > 1 && value.ends_with('/') {
        value.pop();
    }
    value
}
