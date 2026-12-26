//! The Mac's cameras through AVFoundation.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::EventStream;
use trail_tools::{HostCameraAuthorizationState, HostCameraInventory, HostCameraInventoryEntry, HostCameraKind};

use crate::native::host_cameras;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CameraHostAuthorization {
    Authorized,
    Denied,
    Restricted,
    NotDetermined,
}

impl CameraHostAuthorization {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Authorized => "authorized",
            Self::Denied => "denied",
            Self::Restricted => "restricted",
            Self::NotDetermined => "notDetermined",
        }
    }

    pub fn tool_value(self) -> HostCameraAuthorizationState {
        match self {
            Self::Authorized => HostCameraAuthorizationState::Authorized,
            Self::Denied => HostCameraAuthorizationState::Denied,
            Self::Restricted => HostCameraAuthorizationState::Restricted,
            Self::NotDetermined => HostCameraAuthorizationState::NotDetermined,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CameraHostDeviceKind {
    BuiltIn,
    External,
    Continuity,
    DeskView,
    Virtual,
}

impl CameraHostDeviceKind {
    pub fn tool_value(self) -> HostCameraKind {
        match self {
            Self::BuiltIn => HostCameraKind::BuiltIn,
            Self::External => HostCameraKind::External,
            Self::Continuity => HostCameraKind::Continuity,
            Self::DeskView => HostCameraKind::DeskView,
            Self::Virtual => HostCameraKind::Virtual,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CameraHostDevice {
    pub id: String,
    pub name: String,
    pub kind: CameraHostDeviceKind,
}

pub struct CameraHostCatalog;

impl CameraHostCatalog {
    pub fn authorization() -> CameraHostAuthorization {
        host_cameras::authorization()
    }

    /// Requests access only when a source is being prepared, after the person chose the camera.
    /// Discovery stays free of side effects.
    pub async fn request_authorization_if_needed() -> CameraHostAuthorization {
        if Self::authorization() != CameraHostAuthorization::NotDetermined {
            return Self::authorization();
        }
        host_cameras::request_access().await;
        Self::authorization()
    }

    pub fn devices() -> Vec<CameraHostDevice> {
        host_cameras::devices()
    }

    pub fn default_device_id() -> Option<String> {
        host_cameras::default_device_id()
    }

    /// A signal each time a Mac camera is plugged in or out (USB, Continuity Camera coming in
    /// range), until the stream is dropped: the discovery session's `devices` changes by key-value
    /// observing, with no read in between. The camera grant has no notification: a change made in
    /// System Settings is not signalled.
    pub fn changes() -> EventStream<()> {
        host_cameras::changes()
    }
}

/// The Mac's cameras as the tool providers of every platform see them, so a camera's kind and
/// Trail's camera grant read the same everywhere.
#[derive(Debug, Clone, Copy, Default)]
pub struct SystemHostCameraInventory;

#[async_trait]
impl HostCameraInventory for SystemHostCameraInventory {
    fn authorization(&self) -> HostCameraAuthorizationState {
        CameraHostCatalog::authorization().tool_value()
    }

    async fn request_authorization_if_needed(&self) -> HostCameraAuthorizationState {
        CameraHostCatalog::request_authorization_if_needed().await.tool_value()
    }

    fn entries(&self) -> Vec<HostCameraInventoryEntry> {
        CameraHostCatalog::devices()
            .into_iter()
            .map(|device| HostCameraInventoryEntry {
                unique_id: device.id,
                name: device.name,
                kind: device.kind.tool_value(),
            })
            .collect()
    }
}
