//! The host's camera grant and inventory.

use async_trait::async_trait;

use super::{HostCameraAuthorizationState, HostCameraKind};

/// One Mac camera as the host's capture framework sees it: its stable unique ID, display name and
/// nature. A provider whose device reads the Mac camera itself (the Android Emulator) joins its own
/// catalog to these entries by `unique_id`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct HostCameraInventoryEntry {
    pub unique_id: String,
    pub name: String,
    pub kind: HostCameraKind,
}

/// The host's camera grant and inventory, injected by the composition root. One implementation
/// classifies cameras for every platform, so a camera's kind never depends on which device asks.
#[async_trait]
pub trait HostCameraInventory: Send + Sync {
    fn authorization(&self) -> HostCameraAuthorizationState;
    /// Asks the user only while a webcam source is being chosen; discovery never prompts.
    async fn request_authorization_if_needed(&self) -> HostCameraAuthorizationState;
    fn entries(&self) -> Vec<HostCameraInventoryEntry>;
}
