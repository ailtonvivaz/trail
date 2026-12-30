//! H.264 framing shared with the other sources of Annex B screen video.
pub use trail_stream::{
    H264AccessUnit as AndroidH264AccessUnit, H264AnnexBConversionError as AndroidH264AnnexBConversionError,
    H264AnnexBConverter as AndroidH264AnnexBConverter,
};
