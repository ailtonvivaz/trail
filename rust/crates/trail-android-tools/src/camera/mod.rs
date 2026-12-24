//! The Android Emulator's simulated camera: the source its environment scene shows.

mod android_camera_geometry;
mod android_camera_registry;
mod android_camera_storage;
mod android_camera_tool_provider;
mod android_camera_video;

pub use android_camera_geometry::{
    AndroidCameraBackground, AndroidCameraCanvas, AndroidCameraComposeLayout, AndroidCameraImage, AndroidCameraPng,
    AndroidCameraThumbnailLayout,
};
pub use android_camera_registry::{AndroidCameraRegistry, AndroidCameraSelectionRecord, AndroidCameraSelectionStore};
pub use android_camera_storage::AndroidCameraStorage;
pub use android_camera_video::{
    ANDROID_CAMERA_VIDEO_IS_HEVC, AndroidCameraAffine, AndroidCameraRect, AndroidCameraVideoPlacement,
    AndroidCameraVideoPreparing, AndroidCameraVideoUnavailable, android_camera_video_export_failed,
    android_camera_video_invalid_source,
};
