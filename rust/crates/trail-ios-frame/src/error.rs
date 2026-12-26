use trail_base::TrailError;

/// Why a shell could not be drawn. The resolver answers "no frame" for all of them.
#[derive(Debug, Clone, thiserror::Error)]
pub enum IosDeviceFrameResolutionError {
    #[error("DeviceKit PDF {0} could not be rendered.")]
    InvalidPdf(String),
    #[error("DeviceKit raster could not be decoded.")]
    InvalidRaster,
    #[error("DeviceKit nine-slice composition is invalid.")]
    InvalidComposition,
    #[error("DeviceKit artwork could not be rasterized.")]
    RasterizationFailed,
    #[error("DeviceKit artwork contained an unsafe asset name.")]
    UnsafeAssetName,
    #[error("Current screen geometry does not fit the DeviceKit artwork.")]
    GeometryDoesNotFitArtwork,
    #[error("DeviceKit nine-slice metadata is incomplete or invalid.")]
    InvalidNineSlice,
    /// A rectangle, size or frame the frame models refuse.
    #[error("{0}")]
    Model(#[from] TrailError),
}

pub(crate) type FrameResult<T> = Result<T, IosDeviceFrameResolutionError>;
