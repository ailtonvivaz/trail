use std::ffi::c_int;
use std::ptr::{self, NonNull};

use objc2_core_foundation::{CFData, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_media::{
    CMFormatDescription, CMVideoFormatDescriptionCreateFromHEVCParameterSets, CMVideoFormatDescriptionGetCleanAperture,
    CMVideoFormatDescriptionGetDimensions, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms,
};
use trail_ios_toolchain::native::pooled;

/// What CoreMedia derives from a stream's VPS, SPS and PPS.
pub(crate) struct HevcFormat {
    /// The `hvcC` record, when CoreMedia produced one.
    pub record: Option<Vec<u8>>,
    pub clean_aperture: (f64, f64),
    pub dimensions: (i32, i32),
}

/// `Err` is the status CoreMedia refused the sets with. The sets must not be empty.
pub(crate) fn hevc_format(vps: &[u8], sps: &[u8], pps: &[u8]) -> Result<HevcFormat, i32> {
    pooled(|| {
        let sets = [vps, sps, pps];
        let mut pointers = sets.map(|set| NonNull::from(set).cast::<u8>());
        let mut sizes = sets.map(<[u8]>::len);
        let mut description: *const CMFormatDescription = ptr::null();
        // SAFETY: three pointers with their three sizes, all alive for the call, which only reads
        // them; the out pointer is a live local.
        let status = unsafe {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                None,
                sets.len(),
                NonNull::from(&mut pointers).cast(),
                NonNull::from(&mut sizes).cast(),
                4 as c_int,
                None,
                NonNull::from(&mut description),
            )
        };
        let description = match NonNull::new(description.cast_mut()) {
            // SAFETY: a successful creation hands over one reference.
            Some(description) if status == 0 => unsafe { CFRetained::from_raw(description) },
            _ => return Err(status),
        };
        // SAFETY: the description is alive and is a video description.
        let aperture = unsafe { CMVideoFormatDescriptionGetCleanAperture(&description, true) };
        // SAFETY: as above.
        let dimensions = unsafe { CMVideoFormatDescriptionGetDimensions(&description) };
        Ok(HevcFormat {
            record: configuration_atom(&description, "hvcC"),
            clean_aperture: (aperture.size.width, aperture.size.height),
            dimensions: (dimensions.width, dimensions.height),
        })
    })
}

/// The non-empty data a format description carries under the extension atom `name`.
pub(super) fn configuration_atom(description: &CMFormatDescription, name: &'static str) -> Option<Vec<u8>> {
    // SAFETY: a constant string the framework exports for the life of the process.
    let key = unsafe { kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms };
    // SAFETY: the description is alive.
    let atoms = unsafe { description.extension(key) }?;
    let atoms = atoms.downcast_ref::<CFDictionary>()?;
    // SAFETY: the keys of a property list dictionary are strings and its values are objects.
    let atoms: &CFDictionary<CFString, CFType> = unsafe { atoms.cast_unchecked() };
    let atom = atoms.get(&CFString::from_static_str(name))?;
    atom.downcast_ref::<CFData>().map(CFData::to_vec).filter(|data| !data.is_empty())
}
