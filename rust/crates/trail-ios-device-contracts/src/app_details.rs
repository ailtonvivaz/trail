use serde::Deserialize;

/// One installed app as the device's installation proxy describes it
/// (`trail_idevice_generation_app_details_json`). Every field the device did not say is `None`.
/// Sizes are bytes.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceAppDetails {
    pub bundle_identifier: String,
    pub name: Option<String>,
    pub path: Option<String>,
    pub version: Option<String>,
    pub bundle_version: Option<String>,
    #[serde(rename = "minimumOSVersion")]
    pub minimum_os_version: Option<String>,
    /// `DTPlatformVersion`: the SDK the build was made with.
    pub platform_version: Option<String>,
    pub xcode_version: Option<String>,
    pub xcode_build: Option<String>,
    /// `User` or `System`.
    pub application_type: Option<String>,
    pub signer_identity: Option<String>,
    pub get_task_allow: Option<bool>,
    pub beta_reports_active: Option<bool>,
    pub file_sharing_enabled: Option<bool>,
    pub supports_opening_documents_in_place: Option<bool>,
    pub url_schemes: Vec<String>,
    pub link_domains: Vec<String>,
    pub static_disk_usage: Option<i64>,
    pub dynamic_disk_usage: Option<i64>,
}
