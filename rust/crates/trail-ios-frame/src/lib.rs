//! The physical shell of one iOS device: the DeviceKit chrome that belongs to the active Xcode,
//! rasterized and composed for the screen geometry of the moment.
//!
//! The PNG is a transient local rendering of Apple's on-disk artwork; Trail never ships or
//! persists the artwork. Frame discovery and PDF rasterization block, so they run off the async
//! workers, and the rasterization on one queue of its own.
#![cfg(target_os = "macos")]

mod button_placement;
mod chrome_manifest;
mod chrome_source;
mod composition;
mod core_graphics_renderer;
mod device_type;
mod error;
mod frame_builder;
mod frame_resolving;
mod geometry;
mod model_device_type_source;
mod native;
mod rendering;
mod resolver;
mod simulator_device_type_source;
#[cfg(test)]
mod tests;

pub use chrome_source::DEVICE_KIT_CHROME_ROOT;
pub use core_graphics_renderer::{CoreGraphicsIosDeviceFrameRenderer, is_unused_placeholder_artwork};
pub use device_type::{
    FoundationIosDeviceKitPlistReader, IosDeviceKitPlistReading, IosDeviceTypeBundle, IosDeviceTypeSource,
};
pub use error::IosDeviceFrameResolutionError;
pub use frame_resolving::{IosDeviceFrameResolving, IosHardwareButtonUsage};
pub use geometry::{DeviceFrameNativeRadii, volume_jobs_swapped};
pub use model_device_type_source::IosModelDeviceTypeSource;
pub use rendering::{
    IosDeviceFrameNineSliceComposition, IosDeviceFrameNineSlicePiece, IosDeviceFrameRaster, IosDeviceFrameRendering,
    IosDeviceFrameRotation,
};
pub use resolver::IosDeviceFrameResolver;
pub use simulator_device_type_source::{IosSimulatorDeviceTypeSource, IosSimulatorPlistReader};

/// The log of the device shell.
pub static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Ios, "device-frame");
