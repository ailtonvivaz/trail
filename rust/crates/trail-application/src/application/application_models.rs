//! What is installed, what was done to it and what one app says about itself.

use std::time::SystemTime;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::dates;
use crate::text::trimmed;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct InstalledApplication {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub name: String,
    #[serde(rename = "isSystem")]
    pub is_system: bool,
    #[serde(
        rename = "bundlePath",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub bundle_path: Option<String>,
    /// The version people see (iOS `CFBundleShortVersionString`, Android `versionName`), when the
    /// platform says it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// The build (iOS `CFBundleVersion`, Android `versionCode`), when the platform says it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
}

fn non_empty(value: Option<String>) -> Option<String> {
    value.filter(|text| !text.is_empty())
}

impl InstalledApplication {
    pub fn new(
        application_id: impl Into<String>,
        name: impl Into<String>,
        is_system: bool,
        bundle_path: Option<String>,
        version: Option<String>,
        build: Option<String>,
    ) -> TrailResult<Self> {
        let application_id = application_id.into();
        if trimmed(&application_id).is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Application identifier must not be empty.",
            )
            .detail("field", "applicationId"));
        }
        let name = name.into();
        Ok(Self {
            name: if name.is_empty() {
                application_id.clone()
            } else {
                name
            },
            application_id,
            is_system,
            bundle_path,
            version: non_empty(version),
            build: non_empty(build),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationList {
    pub applications: Vec<InstalledApplication>,
    #[serde(
        rename = "selectedApplicationID",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub selected_application_id: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationLaunchOptions {
    pub relaunch: bool,
    pub arguments: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ApplicationOperation {
    #[serde(rename = "select")]
    Select,
    #[serde(rename = "install")]
    Install,
    #[serde(rename = "uninstall")]
    Uninstall,
    #[serde(rename = "launch")]
    Launch,
    #[serde(rename = "activate")]
    Activate,
    #[serde(rename = "terminate")]
    Terminate,
    #[serde(rename = "reset")]
    Reset,
    #[serde(rename = "clear_data")]
    ClearData,
    #[serde(rename = "open_url")]
    OpenUrl,
}

impl ApplicationOperation {
    pub const ALL: [Self; 9] = [
        Self::Select,
        Self::Install,
        Self::Uninstall,
        Self::Launch,
        Self::Activate,
        Self::Terminate,
        Self::Reset,
        Self::ClearData,
        Self::OpenUrl,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Select => "select",
            Self::Install => "install",
            Self::Uninstall => "uninstall",
            Self::Launch => "launch",
            Self::Activate => "activate",
            Self::Terminate => "terminate",
            Self::Reset => "reset",
            Self::ClearData => "clear_data",
            Self::OpenUrl => "open_url",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationOperationReceipt {
    pub operation: ApplicationOperation,
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(
        rename = "applicationID",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub application_id: Option<String>,
    #[serde(
        rename = "selectedApplicationID",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub selected_application_id: Option<String>,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub sequence: u64,
}

/// How an installed build was made. `profile` is Android's profileable build (`<profileable
/// android:shell="true">`, not debuggable, a profiler may attach); iOS cannot tell it from release.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ApplicationBuildType {
    Debug,
    Profile,
    Release,
}

impl ApplicationBuildType {
    pub const ALL: [Self; 3] = [Self::Debug, Self::Profile, Self::Release];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Debug => "debug",
            Self::Profile => "profile",
            Self::Release => "release",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

/// What Trail can do with an installed app's data on this device. `full` is the whole data
/// container (iOS Simulator, a development-signed app on a physical iPhone, a debuggable Android
/// app); `documents` is only the part the app shares (iOS `UIFileSharingEnabled`); `none` is
/// nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ApplicationDataAccess {
    Full,
    Documents,
    None,
}

impl ApplicationDataAccess {
    pub const ALL: [Self; 3] = [Self::Full, Self::Documents, Self::None];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Full => "full",
            Self::Documents => "documents",
            Self::None => "none",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

/// How an installed build was signed for distribution, when its provisioning says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ApplicationDistribution {
    Development,
    AdHoc,
    Enterprise,
    Store,
    System,
    Unknown,
}

impl ApplicationDistribution {
    pub const ALL: [Self; 6] = [
        Self::Development,
        Self::AdHoc,
        Self::Enterprise,
        Self::Store,
        Self::System,
        Self::Unknown,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Development => "development",
            Self::AdHoc => "adHoc",
            Self::Enterprise => "enterprise",
            Self::Store => "store",
            Self::System => "system",
            Self::Unknown => "unknown",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

/// One installed app read on demand (never during `list`): dates, build type, minimum OS, links,
/// sizes. Every field the platform cannot say stays `None`. `new` starts with all of them unset;
/// the empty text a platform reports is unset too, which `normalized` enforces.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplicationDetails {
    pub application: InstalledApplication,
    /// When the app was first installed on this device.
    #[serde(
        default,
        with = "dates::optional",
        skip_serializing_if = "Option::is_none"
    )]
    pub installed_at: Option<SystemTime>,
    /// When the installed build last changed (Android `lastUpdateTime`).
    #[serde(
        default,
        with = "dates::optional",
        skip_serializing_if = "Option::is_none"
    )]
    pub updated_at: Option<SystemTime>,
    /// iOS `MinimumOSVersion`, Android `minSdk` as an API level.
    #[serde(
        rename = "minimumOSVersion",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub minimum_os_version: Option<String>,
    /// The SDK the build targets: iOS `DTPlatformVersion` (the SDK it was built with), Android
    /// `targetSdk` as an API level.
    #[serde(
        rename = "targetSDKVersion",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub target_sdk_version: Option<String>,
    /// Android `compileSdkVersion` from the manifest, as an API level.
    #[serde(
        rename = "compileSDKVersion",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub compile_sdk_version: Option<String>,
    /// iOS: the Xcode that built it, from `DTXcode` ("26.2").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub xcode_version: Option<String>,
    /// iOS: that Xcode's build, from `DTXcodeBuild` ("17C52").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub xcode_build: Option<String>,
    /// How the build was made, when its files tell.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build_type: Option<ApplicationBuildType>,
    /// Custom URL schemes the app declares it opens (`exampleapp`, not `https`).
    pub url_schemes: Vec<String>,
    /// Web domains the app declares as its links (iOS `applinks:`, Android `https` filters).
    pub link_domains: Vec<String>,
    /// Size of the installed app (iOS bundle, Android APKs).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_size_bytes: Option<i64>,
    /// Size of the app's data, only when it was asked for.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_size_bytes: Option<i64>,
    /// The app's data folder on this computer, when it lives there (iOS Simulator).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_container_path: Option<String>,
    /// What Trail can reach of the app's data; `None` when the platform does not say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_access: Option<ApplicationDataAccess>,
    /// How the build was signed for distribution; `None` when it cannot be told.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub distribution: Option<ApplicationDistribution>,
}

impl ApplicationDetails {
    pub fn new(application: InstalledApplication) -> Self {
        Self {
            application,
            installed_at: None,
            updated_at: None,
            minimum_os_version: None,
            target_sdk_version: None,
            compile_sdk_version: None,
            xcode_version: None,
            xcode_build: None,
            build_type: None,
            url_schemes: Vec::new(),
            link_domains: Vec::new(),
            bundle_size_bytes: None,
            data_size_bytes: None,
            data_container_path: None,
            data_access: None,
            distribution: None,
        }
    }

    /// Unsets the version texts a platform reported empty. Providers call it once they filled the
    /// fields.
    #[must_use]
    pub fn normalized(mut self) -> Self {
        for field in [
            &mut self.minimum_os_version,
            &mut self.target_sdk_version,
            &mut self.compile_sdk_version,
            &mut self.xcode_version,
            &mut self.xcode_build,
        ] {
            *field = non_empty(field.take());
        }
        self
    }
}

/// The files an export wrote: the `.app` on iOS, the APKs (base and splits) on Android.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationExport {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub files: Vec<String>,
}
