//! A connection to a GPU's driver, and the objects libva makes on it.
#![allow(unsafe_code)]

use std::ffi::{CStr, c_int, c_uint, c_void};
use std::fs::File;
use std::os::fd::AsRawFd;
use std::path::Path;
use std::ptr::{null, null_mut};

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::sys::{self, Api, CodedBufferSegment, ConfigAttrib, Image, ImageFormat, Plain, VaDisplay, VaId, VaStatus};
use crate::worker::encoder_failure;

/// Every call on it comes from the thread that opened it.
pub(super) struct Display {
    api: &'static Api,
    raw: VaDisplay,
    /// The driver uses the descriptor until the display is terminated.
    _node: File,
}

impl Drop for Display {
    fn drop(&mut self) {
        // SAFETY: the display is initialized and what was made on it is gone.
        unsafe { (self.api.terminate)(self.raw) };
    }
}

impl Display {
    pub(super) fn open(node: &Path) -> TrailResult<Self> {
        let api = sys::api().map_err(|cause| unavailable("libva is not available.").detail("cause", cause))?;
        let file = File::options().read(true).write(true).open(node).map_err(|error| {
            unavailable("The GPU's render node could not be opened.").detail("cause", error.to_string())
        })?;
        // SAFETY: an open DRM descriptor that outlives the display.
        let raw = unsafe { (api.get_display_drm)(file.as_raw_fd()) };
        if raw.is_null() {
            return Err(unavailable("libva has no display for this GPU."));
        }
        // From here on the drop terminates the display, which also frees one that never initialized.
        let display = Self { api, raw, _node: file };
        // Without callbacks libva writes nothing to the daemon's standard output.
        // SAFETY: a valid display; no callback takes no context.
        unsafe {
            (api.set_error_callback)(raw, None, null_mut());
            (api.set_info_callback)(raw, None, null_mut());
        }
        let (mut major, mut minor) = (0, 0);
        // SAFETY: a valid display and two integers to write.
        display.check("vaInitialize", unsafe { (api.initialize)(raw, &mut major, &mut minor) })?;
        Ok(display)
    }

    fn check(&self, operation: &str, status: VaStatus) -> TrailResult<()> {
        if status == sys::STATUS_SUCCESS {
            return Ok(());
        }
        // SAFETY: libva answers a static C string for any status.
        let text = unsafe { CStr::from_ptr((self.api.error_text)(status)) };
        Err(encoder_failure("The GPU's H.264 encoder failed.")
            .detail("operation", operation)
            .detail("status", status.to_string())
            .detail("cause", text.to_string_lossy()))
    }

    pub(super) fn entrypoints(&self, profile: c_int) -> TrailResult<Vec<c_int>> {
        // SAFETY: an initialized display.
        let maximum = unsafe { (self.api.max_num_entrypoints)(self.raw) };
        let mut entrypoints = vec![0; usize::try_from(maximum).unwrap_or(0)];
        let mut count = 0;
        // SAFETY: the list has the room libva asked for.
        let status =
            unsafe { (self.api.query_config_entrypoints)(self.raw, profile, entrypoints.as_mut_ptr(), &mut count) };
        self.check("vaQueryConfigEntrypoints", status)?;
        entrypoints.truncate(usize::try_from(count).unwrap_or(0));
        Ok(entrypoints)
    }

    /// The attributes' flags; none for one the driver does not know.
    pub(super) fn attributes<const N: usize>(
        &self,
        profile: c_int,
        entrypoint: c_int,
        kinds: [c_int; N],
    ) -> TrailResult<[u32; N]> {
        let mut attributes = kinds.map(|kind| ConfigAttrib { kind, value: 0 });
        // SAFETY: the list and its length.
        let status = unsafe {
            (self.api.get_config_attributes)(self.raw, profile, entrypoint, attributes.as_mut_ptr(), N as c_int)
        };
        self.check("vaGetConfigAttributes", status)?;
        Ok(attributes.map(|it| if it.value == sys::ATTRIB_NOT_SUPPORTED { 0 } else { it.value }))
    }

    pub(super) fn create_config(
        &self,
        profile: c_int,
        entrypoint: c_int,
        attributes: &mut [ConfigAttrib],
    ) -> TrailResult<VaId> {
        let mut id = sys::INVALID_ID;
        let count = attributes.len() as c_int;
        // SAFETY: the list, its length and where to write the id.
        let status =
            unsafe { (self.api.create_config)(self.raw, profile, entrypoint, attributes.as_mut_ptr(), count, &mut id) };
        self.check("vaCreateConfig", status)?;
        Ok(id)
    }

    pub(super) fn create_surfaces<const N: usize>(&self, width: usize, height: usize) -> TrailResult<[VaId; N]> {
        let mut ids = [sys::INVALID_ID; N];
        // SAFETY: room for `N` ids and an empty list of attributes.
        let status = unsafe {
            (self.api.create_surfaces)(
                self.raw,
                sys::RT_FORMAT_YUV420,
                width as c_uint,
                height as c_uint,
                ids.as_mut_ptr(),
                N as c_uint,
                null_mut(),
                0,
            )
        };
        self.check("vaCreateSurfaces", status)?;
        Ok(ids)
    }

    pub(super) fn create_context(
        &self,
        config: VaId,
        width: usize,
        height: usize,
        surfaces: &mut [VaId],
    ) -> TrailResult<VaId> {
        let mut id = sys::INVALID_ID;
        // SAFETY: a configuration and surfaces of this display.
        let status = unsafe {
            (self.api.create_context)(
                self.raw,
                config,
                width as c_int,
                height as c_int,
                sys::PROGRESSIVE,
                surfaces.as_mut_ptr(),
                surfaces.len() as c_int,
                &mut id,
            )
        };
        self.check("vaCreateContext", status)?;
        Ok(id)
    }

    /// A buffer the driver fills with an encoded picture.
    pub(super) fn create_coded_buffer(&self, context: VaId, bytes: usize) -> TrailResult<VaId> {
        self.create_buffer(context, sys::BUFFER_ENC_CODED, bytes, null_mut())
    }

    /// A buffer with one structure.
    pub(super) fn create_parameters<T: Plain>(&self, context: VaId, kind: c_int, value: &T) -> TrailResult<VaId> {
        self.create_buffer(context, kind, size_of::<T>(), std::ptr::from_ref(value).cast_mut().cast())
    }

    pub(super) fn create_data(&self, context: VaId, kind: c_int, bytes: &[u8]) -> TrailResult<VaId> {
        self.create_buffer(context, kind, bytes.len(), bytes.as_ptr().cast_mut().cast())
    }

    fn create_buffer(&self, context: VaId, kind: c_int, bytes: usize, data: *mut c_void) -> TrailResult<VaId> {
        let mut id = sys::INVALID_ID;
        // SAFETY: `data` is null or has `bytes` bytes, which libva copies before it returns.
        let status = unsafe { (self.api.create_buffer)(self.raw, context, kind, bytes as c_uint, 1, data, &mut id) };
        self.check("vaCreateBuffer", status)?;
        Ok(id)
    }

    pub(super) fn create_nv12_image(&self, width: usize, height: usize) -> TrailResult<Image> {
        let mut format =
            ImageFormat { fourcc: sys::FOURCC_NV12, byte_order: sys::LSB_FIRST, bits_per_pixel: 12, ..Plain::zeroed() };
        let mut image = Image::zeroed();
        // SAFETY: a format to read and an image to write.
        let status =
            unsafe { (self.api.create_image)(self.raw, &mut format, width as c_int, height as c_int, &mut image) };
        self.check("vaCreateImage", status)?;
        Ok(image)
    }

    /// Lends the image's memory to `fill`.
    pub(super) fn write_image(&self, image: &Image, fill: impl FnOnce(&mut [u8])) -> TrailResult<()> {
        let mut memory = null_mut();
        // SAFETY: the image's own buffer.
        self.check("vaMapBuffer", unsafe { (self.api.map_buffer)(self.raw, image.buffer, &mut memory) })?;
        if !memory.is_null() {
            // SAFETY: the driver mapped `data_size` bytes, and nothing else touches them until the
            // buffer is unmapped.
            fill(unsafe { std::slice::from_raw_parts_mut(memory.cast(), image.data_size as usize) });
        }
        // SAFETY: mapped above; the slice is gone.
        self.check("vaUnmapBuffer", unsafe { (self.api.unmap_buffer)(self.raw, image.buffer) })?;
        if memory.is_null() { Err(encoder_failure("The GPU's driver lent no memory for a frame.")) } else { Ok(()) }
    }

    /// Copies the image to a surface of the same size.
    pub(super) fn put_image(&self, image: &Image, surface: VaId) -> TrailResult<()> {
        let (width, height) = (c_uint::from(image.width), c_uint::from(image.height));
        // SAFETY: an unmapped image and a surface of this display.
        let status = unsafe {
            (self.api.put_image)(self.raw, surface, image.image_id, 0, 0, width, height, 0, 0, width, height)
        };
        self.check("vaPutImage", status)
    }

    /// Encodes `surface` with these parameters and waits until it is done.
    pub(super) fn render(&self, context: VaId, surface: VaId, parameters: &mut [VaId]) -> TrailResult<()> {
        // SAFETY: a context and a surface of this display.
        self.check("vaBeginPicture", unsafe { (self.api.begin_picture)(self.raw, context, surface) })?;
        // SAFETY: the list and its length, inside a picture.
        let rendered =
            unsafe { (self.api.render_picture)(self.raw, context, parameters.as_mut_ptr(), parameters.len() as c_int) };
        // A picture that began always ends.
        // SAFETY: the picture began above.
        let ended = unsafe { (self.api.end_picture)(self.raw, context) };
        self.check("vaRenderPicture", rendered)?;
        self.check("vaEndPicture", ended)?;
        // SAFETY: the surface being encoded.
        self.check("vaSyncSurface", unsafe { (self.api.sync_surface)(self.raw, surface) })
    }

    /// Appends the encoded picture in `buffer` to `output`; answers the status flags of its pieces.
    pub(super) fn read_coded_buffer(&self, buffer: VaId, output: &mut Vec<u8>) -> TrailResult<u32> {
        let mut memory = null_mut();
        // SAFETY: a coded buffer whose picture is done.
        self.check("vaMapBuffer", unsafe { (self.api.map_buffer)(self.raw, buffer, &mut memory) })?;
        let mut flags = 0;
        let mut next: *const CodedBufferSegment = memory.cast_const().cast();
        while next != null() {
            // SAFETY: a mapped coded buffer is a list of segments that ends with null.
            let segment = unsafe { &*next };
            flags |= segment.status;
            if !segment.data.is_null() {
                // SAFETY: the segment's bytes, valid while the buffer is mapped.
                output.extend_from_slice(unsafe { std::slice::from_raw_parts(segment.data, segment.size as usize) });
            }
            next = segment.next;
        }
        // SAFETY: mapped above; nothing keeps a pointer into it.
        self.check("vaUnmapBuffer", unsafe { (self.api.unmap_buffer)(self.raw, buffer) })?;
        Ok(flags)
    }

    pub(super) fn destroy_buffer(&self, id: VaId) {
        // SAFETY: a buffer of this display that nothing uses anymore.
        unsafe { (self.api.destroy_buffer)(self.raw, id) };
    }

    pub(super) fn destroy_image(&self, image: &Image) {
        // SAFETY: as above.
        unsafe { (self.api.destroy_image)(self.raw, image.image_id) };
    }

    pub(super) fn destroy_context(&self, id: VaId) {
        // SAFETY: as above.
        unsafe { (self.api.destroy_context)(self.raw, id) };
    }

    pub(super) fn destroy_surfaces(&self, ids: &mut [VaId]) {
        // SAFETY: as above.
        unsafe { (self.api.destroy_surfaces)(self.raw, ids.as_mut_ptr(), ids.len() as c_int) };
    }

    pub(super) fn destroy_config(&self, id: VaId) {
        // SAFETY: as above.
        unsafe { (self.api.destroy_config)(self.raw, id) };
    }
}

pub(super) fn unavailable(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
}
