//! The physical shell of one iOS device: the DeviceKit chrome that belongs to the active Xcode,
//! rasterized and composed for the screen geometry of the moment.
//!
//! The PNG is a transient local rendering of Apple's on-disk artwork; Trail never ships or
//! persists the artwork. Frame discovery and PDF rasterization block, so they run off the async
//! workers, and the rasterization on one queue of its own.
//!
//! The artwork comes with Xcode, so off the Mac only the contract is here and no device has a shell.
#![cfg(any(target_os = "macos", target_os = "linux", windows))]

#[cfg(target_os = "macos")]
mod button_placement;
#[cfg(target_os = "macos")]
mod chrome_manifest;
#[cfg(target_os = "macos")]
mod chrome_source;
#[cfg(target_os = "macos")]
mod composition;
#[cfg(target_os = "macos")]
mod core_graphics_renderer;
#[cfg(target_os = "macos")]
mod device_type;
#[cfg(target_os = "macos")]
mod error;
#[cfg(target_os = "macos")]
mod frame_builder;
mod frame_resolving;
#[cfg(target_os = "macos")]
mod geometry;
#[cfg(target_os = "macos")]
mod model_device_type_source;
#[cfg(target_os = "macos")]
mod native;
#[cfg(target_os = "macos")]
mod rendering;
#[cfg(target_os = "macos")]
mod resolver;
#[cfg(target_os = "macos")]
mod simulator_device_type_source;
#[cfg(all(test, target_os = "macos"))]
mod tests;

#[cfg(target_os = "macos")]
pub use chrome_source::DEVICE_KIT_CHROME_ROOT;
#[cfg(target_os = "macos")]
pub use core_graphics_renderer::{CoreGraphicsIosDeviceFrameRenderer, is_unused_placeholder_artwork};
#[cfg(target_os = "macos")]
pub use device_type::{
    FoundationIosDeviceKitPlistReader, IosDeviceKitPlistReading, IosDeviceTypeBundle, IosDeviceTypeSource,
};
#[cfg(target_os = "macos")]
pub use error::IosDeviceFrameResolutionError;
pub use frame_resolving::{IosDeviceFrameResolving, IosHardwareButtonUsage};
#[cfg(target_os = "macos")]
pub use geometry::{DeviceFrameNativeRadii, volume_jobs_swapped};
#[cfg(target_os = "macos")]
pub use model_device_type_source::IosModelDeviceTypeSource;
#[cfg(target_os = "macos")]
pub use rendering::{
    IosDeviceFrameNineSliceComposition, IosDeviceFrameNineSlicePiece, IosDeviceFrameRaster, IosDeviceFrameRendering,
    IosDeviceFrameRotation,
};
#[cfg(target_os = "macos")]
pub use resolver::IosDeviceFrameResolver;
#[cfg(target_os = "macos")]
pub use simulator_device_type_source::{IosSimulatorDeviceTypeSource, IosSimulatorPlistReader};

/// The log of the device shell.
#[cfg(target_os = "macos")]
pub static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Ios, "device-frame");
