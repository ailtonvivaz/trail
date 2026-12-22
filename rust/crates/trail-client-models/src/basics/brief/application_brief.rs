use serde::{Deserialize, Serialize};

use crate::basics::{
    ApplicationBuildType, ApplicationContextSnapshot, ApplicationContextSurface,
    ApplicationDataAccess, ApplicationDetails, ApplicationDistribution, ApplicationList,
    ApplicationOperation, ApplicationOperationReceipt, InstalledApplication, Timestamp,
};

/// The brief form of an application operation (open, activate, terminate, install, URL…):
/// `{"operation":"launch","app":"com.x","completed":true}`. A receipt that came back means the
/// operation completed. Not in it: device, session, generation, sequence and `metadata`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationBrief {
    pub operation: ApplicationOperation,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    pub completed: bool,
}

impl ApplicationBrief {
    pub fn new(operation: ApplicationOperation, app: Option<String>) -> Self {
        Self {
            operation,
            app,
            completed: true,
        }
    }
}

impl From<&ApplicationOperationReceipt> for ApplicationBrief {
    fn from(receipt: &ApplicationOperationReceipt) -> Self {
        Self::new(
            receipt.operation,
            receipt
                .application_id
                .clone()
                .or_else(|| receipt.selected_application_id.clone()),
        )
    }
}

/// The focused surface and the client's selection on this device. A split screen lists the focused
/// application first.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationFrontBrief {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    pub surface: ApplicationContextSurface,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub visible: Option<Vec<String>>,
    #[serde(rename = "deviceId", skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    #[serde(
        rename = "selectedApplicationId",
        skip_serializing_if = "Option::is_none"
    )]
    pub selected_application_id: Option<String>,
}

impl From<&ApplicationContextSnapshot> for ApplicationFrontBrief {
    fn from(context: &ApplicationContextSnapshot) -> Self {
        Self {
            app: context.surface_application_id.clone(),
            surface: context.surface,
            visible: context
                .visible_application_ids
                .clone()
                .filter(|visible| visible.len() > 1),
            device_id: Some(context.device_id.clone()),
            selected_application_id: context.selected_application_id.clone(),
        }
    }
}

/// One installed application in the list: what an agent picks an `applicationId` by. Not in it:
/// `bundlePath`, a path on the host the agent never uses.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationEntryBrief {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub name: String,
    #[serde(rename = "isSystem")]
    pub is_system: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
}

impl From<&InstalledApplication> for ApplicationEntryBrief {
    fn from(application: &InstalledApplication) -> Self {
        Self {
            application_id: application.application_id.clone(),
            name: application.name.clone(),
            is_system: application.is_system,
            version: application.version.clone(),
            build: application.build.clone(),
        }
    }
}

/// The installed applications, without `bundlePath` and `metadata`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationListBrief {
    pub applications: Vec<ApplicationEntryBrief>,
    #[serde(
        rename = "selectedApplicationId",
        skip_serializing_if = "Option::is_none"
    )]
    pub selected_application_id: Option<String>,
}

impl From<&ApplicationList> for ApplicationListBrief {
    fn from(list: &ApplicationList) -> Self {
        Self {
            applications: list
                .applications
                .iter()
                .map(ApplicationEntryBrief::from)
                .collect(),
            selected_application_id: list.selected_application_id.clone(),
        }
    }
}

/// One installed app read on demand: the same fields as [`ApplicationDetails`], without `metadata`.
/// `urlSchemes` and `linkDomains` only when not empty.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ApplicationInfoBrief {
    pub application: InstalledApplication,
    #[serde(rename = "installedAt", skip_serializing_if = "Option::is_none")]
    pub installed_at: Option<Timestamp>,
    #[serde(rename = "updatedAt", skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<Timestamp>,
    #[serde(rename = "minimumOSVersion", skip_serializing_if = "Option::is_none")]
    pub minimum_os_version: Option<String>,
    #[serde(rename = "targetSDKVersion", skip_serializing_if = "Option::is_none")]
    pub target_sdk_version: Option<String>,
    #[serde(rename = "compileSDKVersion", skip_serializing_if = "Option::is_none")]
    pub compile_sdk_version: Option<String>,
    #[serde(rename = "xcodeVersion", skip_serializing_if = "Option::is_none")]
    pub xcode_version: Option<String>,
    #[serde(rename = "xcodeBuild", skip_serializing_if = "Option::is_none")]
    pub xcode_build: Option<String>,
    #[serde(rename = "buildType", skip_serializing_if = "Option::is_none")]
    pub build_type: Option<ApplicationBuildType>,
    #[serde(rename = "urlSchemes", skip_serializing_if = "Option::is_none")]
    pub url_schemes: Option<Vec<String>>,
    #[serde(rename = "linkDomains", skip_serializing_if = "Option::is_none")]
    pub link_domains: Option<Vec<String>>,
    #[serde(rename = "bundleSizeBytes", skip_serializing_if = "Option::is_none")]
    pub bundle_size_bytes: Option<i64>,
    #[serde(rename = "dataSizeBytes", skip_serializing_if = "Option::is_none")]
    pub data_size_bytes: Option<i64>,
    #[serde(rename = "dataContainerPath", skip_serializing_if = "Option::is_none")]
    pub data_container_path: Option<String>,
    #[serde(rename = "dataAccess", skip_serializing_if = "Option::is_none")]
    pub data_access: Option<ApplicationDataAccess>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub distribution: Option<ApplicationDistribution>,
}

impl From<&ApplicationDetails> for ApplicationInfoBrief {
    fn from(details: &ApplicationDetails) -> Self {
        let non_empty = |list: &Vec<String>| (!list.is_empty()).then(|| list.clone());
        Self {
            application: details.application.clone(),
            installed_at: details.installed_at,
            updated_at: details.updated_at,
            minimum_os_version: details.minimum_os_version.clone(),
            target_sdk_version: details.target_sdk_version.clone(),
            compile_sdk_version: details.compile_sdk_version.clone(),
            xcode_version: details.xcode_version.clone(),
            xcode_build: details.xcode_build.clone(),
            build_type: details.build_type,
            url_schemes: non_empty(&details.url_schemes),
            link_domains: non_empty(&details.link_domains),
            bundle_size_bytes: details.bundle_size_bytes,
            data_size_bytes: details.data_size_bytes,
            data_container_path: details.data_container_path.clone(),
            data_access: details.data_access,
            distribution: details.distribution,
        }
    }
}
