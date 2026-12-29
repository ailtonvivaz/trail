//! Applications installed on a device and what Trail does with them.

use serde::{Deserialize, Serialize};

use super::{ResponseMetadata, Timestamp};

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct InstalledApplication {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub name: String,
    #[serde(rename = "isSystem")]
    pub is_system: bool,
    #[serde(rename = "bundlePath", skip_serializing_if = "Option::is_none")]
    pub bundle_path: Option<String>,
    /// The version people see (iOS `CFBundleShortVersionString`, Android `versionName`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// The build (iOS `CFBundleVersion`, Android `versionCode`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationList {
    pub applications: Vec<InstalledApplication>,
    #[serde(rename = "selectedApplicationID", skip_serializing_if = "Option::is_none")]
    pub selected_application_id: Option<String>,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationLaunchOptions {
    pub relaunch: bool,
    pub arguments: Vec<String>,
}

crate::wire_enum! {
    ApplicationOperation {
        Select => "select",
        Install => "install",
        Uninstall => "uninstall",
        Launch => "launch",
        Activate => "activate",
        Terminate => "terminate",
        Reset => "reset",
        ClearData => "clear_data",
        OpenUrl => "open_url",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationOperationReceipt {
    pub operation: ApplicationOperation,
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "applicationID", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "selectedApplicationID", skip_serializing_if = "Option::is_none")]
    pub selected_application_id: Option<String>,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub sequence: u64,
    pub metadata: ResponseMetadata,
}

/// What a client asks of an application, before it is sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClientApplicationOperation {
    Select(String),
    Install(String),
    Uninstall(String),
    Launch(Option<String>, ApplicationLaunchOptions),
    Activate(Option<String>),
    Terminate(Option<String>),
    Reset(Option<String>),
    ClearData(Option<String>),
    OpenUrl(String),
}

crate::wire_enum! {
    /// How an installed build was made.
    ApplicationBuildType {
        Debug => "debug",
        Profile => "profile",
        Release => "release",
    }
}

crate::wire_enum! {
    /// What Trail can reach of an installed app's data on the device.
    ApplicationDataAccess {
        Full => "full",
        Documents => "documents",
        None => "none",
    }
}

crate::wire_enum! {
    /// How an installed build was signed for distribution.
    ApplicationDistribution {
        Development => "development",
        AdHoc => "adHoc",
        Enterprise => "enterprise",
        Store => "store",
        System => "system",
        Unknown => "unknown",
    }
}

/// One installed app read on demand. Absent fields are ones the platform cannot say.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationDetails {
    pub application: InstalledApplication,
    #[serde(rename = "installedAt", skip_serializing_if = "Option::is_none")]
    pub installed_at: Option<Timestamp>,
    #[serde(rename = "updatedAt", skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<Timestamp>,
    #[serde(rename = "minimumOSVersion", skip_serializing_if = "Option::is_none")]
    pub minimum_os_version: Option<String>,
    /// iOS: the SDK it was built with (`DTPlatformVersion`); Android: `targetSdk`.
    #[serde(rename = "targetSDKVersion", skip_serializing_if = "Option::is_none")]
    pub target_sdk_version: Option<String>,
    /// Android only: `compileSdkVersion`.
    #[serde(rename = "compileSDKVersion", skip_serializing_if = "Option::is_none")]
    pub compile_sdk_version: Option<String>,
    /// iOS only: the Xcode that built it ("26.2") and its build ("17C52").
    #[serde(rename = "xcodeVersion", skip_serializing_if = "Option::is_none")]
    pub xcode_version: Option<String>,
    #[serde(rename = "xcodeBuild", skip_serializing_if = "Option::is_none")]
    pub xcode_build: Option<String>,
    /// How the build was made (`profile` only on Android).
    #[serde(rename = "buildType", skip_serializing_if = "Option::is_none")]
    pub build_type: Option<ApplicationBuildType>,
    #[serde(rename = "pushUnavailableReason", skip_serializing_if = "Option::is_none")]
    pub push_unavailable_reason: Option<String>,
    /// Custom URL schemes the app declares it opens.
    #[serde(rename = "urlSchemes")]
    pub url_schemes: Vec<String>,
    /// Web domains the app declares as its links.
    #[serde(rename = "linkDomains")]
    pub link_domains: Vec<String>,
    #[serde(rename = "bundleSizeBytes", skip_serializing_if = "Option::is_none")]
    pub bundle_size_bytes: Option<i64>,
    #[serde(rename = "dataSizeBytes", skip_serializing_if = "Option::is_none")]
    pub data_size_bytes: Option<i64>,
    /// The app's data folder on this Mac (iOS Simulator only).
    #[serde(rename = "dataContainerPath", skip_serializing_if = "Option::is_none")]
    pub data_container_path: Option<String>,
    /// What Trail can reach of the app's data; absent when the daemon does not say.
    #[serde(rename = "dataAccess", skip_serializing_if = "Option::is_none")]
    pub data_access: Option<ApplicationDataAccess>,
    /// How the build was signed for distribution; absent when it cannot be told.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub distribution: Option<ApplicationDistribution>,
    pub metadata: ResponseMetadata,
}

/// The files an export wrote on this Mac.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationExport {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub files: Vec<String>,
    pub metadata: ResponseMetadata,
}
