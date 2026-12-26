use std::ffi::c_int;
use std::ptr::{self, NonNull};

use objc2_core_foundation::{CFArray, CFData, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_media::{
    CMBlockBuffer, CMFormatDescription, CMSampleBuffer, CMVideoFormatDescriptionGetH264ParameterSetAtIndex,
    kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms, kCMSampleAttachmentKey_NotSync,
};

/// An encoded sample, borrowed for as long as the encoder lends it.
pub(crate) struct Sample<'a>(&'a CMSampleBuffer);

impl<'a> Sample<'a> {
    pub(super) fn new(buffer: &'a CMSampleBuffer) -> Self {
        Self(buffer)
    }

    /// `None` while the data is not ready.
    pub(crate) fn data(&self) -> Option<SampleData> {
        // SAFETY: the sample buffer is alive.
        unsafe { self.0.data_is_ready().then(|| self.0.data_buffer()).flatten().map(SampleData) }
    }

    pub(crate) fn format_description(&self) -> Option<FormatDescription> {
        // SAFETY: the sample buffer is alive.
        unsafe { self.0.format_description() }.map(FormatDescription)
    }

    pub(crate) fn is_marked_not_sync(&self) -> bool {
        // SAFETY: the sample buffer is alive and nothing is created.
        let Some(attachments) = (unsafe { self.0.sample_attachments_array(false) }) else { return false };
        // SAFETY: CoreMedia documents this array as one dictionary with string keys per sample.
        let attachments: &CFArray<CFDictionary<CFString, CFType>> = unsafe { attachments.cast_unchecked() };
        // SAFETY: a constant string the framework exports for the life of the process.
        let key = unsafe { kCMSampleAttachmentKey_NotSync };
        attachments.get(0).is_some_and(|first| first.contains_key(key))
    }
}

pub(crate) struct SampleData(CFRetained<CMBlockBuffer>);

impl SampleData {
    pub(crate) fn len(&self) -> usize {
        // SAFETY: the block buffer is alive.
        unsafe { self.0.data_length() }
    }

    pub(crate) fn copy(&self) -> Result<Vec<u8>, i32> {
        let mut bytes = vec![0; self.len()];
        let destination = NonNull::from(bytes.as_mut_slice()).cast();
        // SAFETY: the destination holds exactly the number of bytes asked for.
        let status = unsafe { self.0.copy_data_bytes(0, bytes.len(), destination) };
        if status == 0 { Ok(bytes) } else { Err(status) }
    }
}

/// What a format description says under the `avcC` extension atom.
pub(crate) enum AvccAtom {
    Absent,
    NotADictionary,
    NotOnePayload,
    Payload(Vec<u8>),
}

pub(crate) struct ParameterSet {
    pub status: i32,
    pub bytes: Option<Vec<u8>>,
    pub count: usize,
    pub nal_unit_header_length: usize,
}

pub(crate) struct FormatDescription(CFRetained<CMFormatDescription>);

impl FormatDescription {
    pub(crate) fn avcc_atom(&self) -> AvccAtom {
        // SAFETY: a constant string the framework exports for the life of the process.
        let key = unsafe { kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms };
        // SAFETY: the description is alive.
        let Some(atoms) = (unsafe { self.0.extension(key) }) else { return AvccAtom::Absent };
        let Some(atoms) = atoms.downcast_ref::<CFDictionary>() else { return AvccAtom::NotADictionary };
        // SAFETY: the keys of a property list dictionary are strings and its values are objects.
        let atoms: &CFDictionary<CFString, CFType> = unsafe { atoms.cast_unchecked() };
        let Some(atom) = atoms.get(&CFString::from_static_str("avcC")) else { return AvccAtom::Absent };
        if let Some(data) = atom.downcast_ref::<CFData>() {
            return AvccAtom::Payload(data.to_vec());
        }
        let Some(values) = atom.downcast_ref::<CFArray>() else { return AvccAtom::NotOnePayload };
        // SAFETY: a property list array holds objects.
        let values: &CFArray<CFType> = unsafe { values.cast_unchecked() };
        match values.get(0).filter(|_| values.len() == 1).as_deref().and_then(|value| value.downcast_ref::<CFData>()) {
            Some(data) => AvccAtom::Payload(data.to_vec()),
            None => AvccAtom::NotOnePayload,
        }
    }

    pub(crate) fn parameter_set(&self, index: usize) -> ParameterSet {
        let mut pointer: *const u8 = ptr::null();
        let mut size = 0;
        let mut count = 0;
        let mut header_length: c_int = 0;
        // SAFETY: the description is alive and every out pointer is a live local.
        let status = unsafe {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                &self.0,
                index,
                &mut pointer,
                &mut size,
                &mut count,
                &mut header_length,
            )
        };
        let bytes = (status == 0 && !pointer.is_null() && size > 0).then(|| {
            // SAFETY: on success the pointer is to `size` bytes owned by the description, copied
            // while it is alive.
            unsafe { std::slice::from_raw_parts(pointer, size) }.to_vec()
        });
        ParameterSet { status, bytes, count, nal_unit_header_length: usize::try_from(header_length).unwrap_or(0) }
    }
}

#[cfg(test)]
impl FormatDescription {
    /// A 2×2 H.264 description that carries `atom` as its `avcC`.
    pub(crate) fn with_avcc_atom(atom: &[u8]) -> Self {
        use objc2_core_media::{CMVideoFormatDescriptionCreate, kCMVideoCodecType_H264};

        let data = CFData::from_bytes(atom);
        let data: &CFType = &data;
        let atoms = CFDictionary::<CFString, CFType>::from_slices(&[&CFString::from_static_str("avcC")], &[data]);
        // SAFETY: a constant string the framework exports for the life of the process.
        let key = unsafe { kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms };
        let atoms: &CFType = atoms.as_opaque();
        let extensions = CFDictionary::<CFString, CFType>::from_slices(&[key], &[atoms]);
        let mut description: *const CMFormatDescription = ptr::null();
        // SAFETY: the extensions are a property list and the out pointer is a live local.
        let status = unsafe {
            CMVideoFormatDescriptionCreate(
                None,
                kCMVideoCodecType_H264,
                2,
                2,
                Some(extensions.as_opaque()),
                NonNull::from(&mut description),
            )
        };
        assert_eq!(status, 0);
        let description = NonNull::new(description.cast_mut()).expect("success hands over a description");
        // SAFETY: a successful creation hands over one reference.
        Self(unsafe { CFRetained::from_raw(description) })
    }
}
