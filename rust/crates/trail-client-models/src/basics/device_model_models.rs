//! The 3D model of a device.

use serde::{Deserialize, Serialize};

use super::ResponseMetadata;

crate::wire_enum! {
    /// What a device model shows. `foldable3d` is a multi-panel device with a real hinge.
    DeviceModelKind {
        Foldable3d => "foldable3d",
    }
}

crate::wire_enum! {
    DeviceModelFormat {
        // Apple's model asset.
        Usdz => "usdz",
        // An Android fold's skin art, packed by Trail (`AndroidFoldArtPackage`); the client builds
        // the model from it.
        AndroidFoldArt => "androidFoldArt",
    }
}

impl DeviceModelFormat {
    /// File extension a downloaded model keeps.
    pub fn file_extension(self) -> &'static str {
        self.as_str()
    }
}

/// A content-addressed 3D model of one device, served by the daemon that found it on its host. The
/// bytes are not part of the descriptor: the client reads them in bounded chunks and checks size and
/// `sha256`. `source_revision` names where the host found the model (toolchain build, relative path,
/// modification time) and never carries an absolute host path.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceModelDescriptor {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub kind: DeviceModelKind,
    pub format: DeviceModelFormat,
    pub sha256: String,
    pub byte_count: i64,
    pub source_revision: String,
    /// The finishes the model carries (for example Dark and Light).
    pub variants: Vec<String>,
    pub metadata: ResponseMetadata,
}

impl DeviceModelDescriptor {
    /// Largest model the protocol carries.
    pub const MAXIMUM_BYTE_COUNT: i64 = 64 * 1_024 * 1_024;
}
