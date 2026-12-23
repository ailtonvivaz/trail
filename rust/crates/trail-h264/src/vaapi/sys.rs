//! The part of libva (2.x ABI) that encoding H.264 uses, loaded when it is there. Layouts are
//! checked at compile time against the sizes of the C headers.
#![allow(unsafe_code)]

use std::ffi::{c_char, c_int, c_uint, c_void};
use std::sync::OnceLock;

use libloading::Library;

pub(super) type VaDisplay = *mut c_void;
pub(super) type VaStatus = c_int;
/// Configurations, contexts, surfaces, buffers and images are all named by one of these.
pub(super) type VaId = c_uint;

pub(super) const STATUS_SUCCESS: VaStatus = 0;
pub(super) const INVALID_ID: VaId = 0xFFFF_FFFF;

pub(super) const PROFILE_H264_MAIN: c_int = 6;
pub(super) const ENTRYPOINT_ENC_SLICE: c_int = 6;
pub(super) const ENTRYPOINT_ENC_SLICE_LOW_POWER: c_int = 8;

pub(super) const ATTRIB_RT_FORMAT: c_int = 0;
pub(super) const ATTRIB_RATE_CONTROL: c_int = 5;
pub(super) const ATTRIB_ENC_PACKED_HEADERS: c_int = 10;
pub(super) const ATTRIB_NOT_SUPPORTED: u32 = 0x8000_0000;

pub(super) const RT_FORMAT_YUV420: u32 = 1;
pub(super) const RC_CBR: u32 = 0x2;
pub(super) const RC_VBR: u32 = 0x4;
pub(super) const RC_CQP: u32 = 0x10;
pub(super) const PACKED_HEADER_SEQUENCE: u32 = 1;
pub(super) const PROGRESSIVE: c_int = 1;
pub(super) const FOURCC_NV12: u32 = 0x3231_564E;
pub(super) const LSB_FIRST: u32 = 1;

pub(super) const BUFFER_ENC_CODED: c_int = 21;
pub(super) const BUFFER_ENC_SEQUENCE: c_int = 22;
pub(super) const BUFFER_ENC_PICTURE: c_int = 23;
pub(super) const BUFFER_ENC_SLICE: c_int = 24;
pub(super) const BUFFER_ENC_PACKED_HEADER: c_int = 25;
pub(super) const BUFFER_ENC_PACKED_HEADER_DATA: c_int = 26;
pub(super) const BUFFER_ENC_MISC: c_int = 27;

pub(super) const MISC_FRAME_RATE: u32 = 0;
pub(super) const MISC_RATE_CONTROL: u32 = 1;
pub(super) const MISC_HRD: u32 = 5;

pub(super) const PICTURE_INVALID: u32 = 0x1;
pub(super) const PICTURE_SHORT_TERM_REFERENCE: u32 = 0x8;

pub(super) const CODED_SLICE_OVERFLOW: u32 = 0x200;
pub(super) const CODED_BAD_BITSTREAM: u32 = 0x8000;

/// A C structure made of integers only, for which all zeros is a value.
///
/// # Safety
///
/// Every field accepts any bits.
pub(super) unsafe trait Plain: Copy {
    fn zeroed() -> Self {
        // SAFETY: the trait's promise.
        unsafe { std::mem::zeroed() }
    }
}

macro_rules! plain {
    ($($(#[$doc:meta])* struct $name:ident: $size:literal { $($field:ident: $type:ty,)* })*) => {$(
        $(#[$doc])*
        #[repr(C)]
        #[derive(Clone, Copy)]
        #[allow(dead_code)]
        pub(super) struct $name { $(pub(super) $field: $type,)* }

        const _: () = assert!(size_of::<$name>() == $size);

        // SAFETY: a structure of integers.
        unsafe impl Plain for $name {}
    )*};
}

plain! {
    struct ConfigAttrib: 8 {
        kind: c_int,
        value: u32,
    }

    struct ImageFormat: 48 {
        fourcc: u32,
        byte_order: u32,
        bits_per_pixel: u32,
        depth: u32,
        red_mask: u32,
        green_mask: u32,
        blue_mask: u32,
        alpha_mask: u32,
        reserved: [u32; 4],
    }

    struct Image: 120 {
        image_id: VaId,
        format: ImageFormat,
        buffer: VaId,
        width: u16,
        height: u16,
        data_size: u32,
        num_planes: u32,
        pitches: [u32; 3],
        offsets: [u32; 3],
        num_palette_entries: i32,
        entry_bytes: i32,
        component_order: [i8; 4],
        reserved: [u32; 4],
    }

    struct PictureH264: 36 {
        picture_id: VaId,
        frame_idx: u32,
        flags: u32,
        top_field_order_cnt: i32,
        bottom_field_order_cnt: i32,
        reserved: [u32; 4],
    }

    struct SequenceParameters: 1132 {
        seq_parameter_set_id: u8,
        level_idc: u8,
        intra_period: u32,
        intra_idr_period: u32,
        ip_period: u32,
        bits_per_second: u32,
        max_num_ref_frames: u32,
        picture_width_in_mbs: u16,
        picture_height_in_mbs: u16,
        seq_fields: u32,
        bit_depth_luma_minus8: u8,
        bit_depth_chroma_minus8: u8,
        num_ref_frames_in_pic_order_cnt_cycle: u8,
        offset_for_non_ref_pic: i32,
        offset_for_top_to_bottom_field: i32,
        offset_for_ref_frame: [i32; 256],
        frame_cropping_flag: u8,
        frame_crop_left_offset: u32,
        frame_crop_right_offset: u32,
        frame_crop_top_offset: u32,
        frame_crop_bottom_offset: u32,
        vui_parameters_present_flag: u8,
        vui_fields: u32,
        aspect_ratio_idc: u8,
        sar_width: u32,
        sar_height: u32,
        num_units_in_tick: u32,
        time_scale: u32,
        reserved: [u32; 4],
    }

    struct PictureParameters: 648 {
        current: PictureH264,
        reference_frames: [PictureH264; 16],
        coded_buffer: VaId,
        pic_parameter_set_id: u8,
        seq_parameter_set_id: u8,
        last_picture: u8,
        frame_num: u16,
        pic_init_qp: u8,
        num_ref_idx_l0_active_minus1: u8,
        num_ref_idx_l1_active_minus1: u8,
        chroma_qp_index_offset: i8,
        second_chroma_qp_index_offset: i8,
        pic_fields: u32,
        reserved: [u32; 4],
    }

    struct SliceParameters: 3140 {
        macroblock_address: u32,
        num_macroblocks: u32,
        macroblock_info: VaId,
        slice_type: u8,
        pic_parameter_set_id: u8,
        idr_pic_id: u16,
        pic_order_cnt_lsb: u16,
        delta_pic_order_cnt_bottom: i32,
        delta_pic_order_cnt: [i32; 2],
        direct_spatial_mv_pred_flag: u8,
        num_ref_idx_active_override_flag: u8,
        num_ref_idx_l0_active_minus1: u8,
        num_ref_idx_l1_active_minus1: u8,
        ref_pic_list0: [PictureH264; 32],
        ref_pic_list1: [PictureH264; 32],
        luma_log2_weight_denom: u8,
        chroma_log2_weight_denom: u8,
        luma_weight_l0_flag: u8,
        luma_weight_l0: [i16; 32],
        luma_offset_l0: [i16; 32],
        chroma_weight_l0_flag: u8,
        chroma_weight_l0: [[i16; 2]; 32],
        chroma_offset_l0: [[i16; 2]; 32],
        luma_weight_l1_flag: u8,
        luma_weight_l1: [i16; 32],
        luma_offset_l1: [i16; 32],
        chroma_weight_l1_flag: u8,
        chroma_weight_l1: [[i16; 2]; 32],
        chroma_offset_l1: [[i16; 2]; 32],
        cabac_init_idc: u8,
        slice_qp_delta: i8,
        disable_deblocking_filter_idc: u8,
        slice_alpha_c0_offset_div2: i8,
        slice_beta_offset_div2: i8,
        reserved: [u32; 4],
    }

    struct PackedHeaderParameters: 28 {
        kind: u32,
        bit_length: u32,
        has_emulation_bytes: u8,
        reserved: [u32; 4],
    }

    /// `VAEncMiscParameterBuffer` and its `VAEncMiscParameterRateControl`.
    struct MiscRateControl: 64 {
        kind: u32,
        bits_per_second: u32,
        target_percentage: u32,
        window_size: u32,
        initial_qp: u32,
        min_qp: u32,
        basic_unit_size: u32,
        rc_flags: u32,
        icq_quality_factor: u32,
        max_qp: u32,
        quality_factor: u32,
        target_frame_size: u32,
        reserved: [u32; 4],
    }

    /// `VAEncMiscParameterBuffer` and its `VAEncMiscParameterFrameRate`.
    struct MiscFrameRate: 28 {
        kind: u32,
        framerate: u32,
        framerate_flags: u32,
        reserved: [u32; 4],
    }

    /// `VAEncMiscParameterBuffer` and its `VAEncMiscParameterHRD`.
    struct MiscHrd: 28 {
        kind: u32,
        initial_buffer_fullness: u32,
        buffer_size: u32,
        reserved: [u32; 4],
    }
}

/// A piece of an encoded picture, linked to the next one.
#[repr(C)]
#[allow(dead_code)]
pub(super) struct CodedBufferSegment {
    pub(super) size: u32,
    pub(super) bit_offset: u32,
    pub(super) status: u32,
    pub(super) reserved: u32,
    pub(super) data: *const u8,
    pub(super) next: *const CodedBufferSegment,
    pub(super) reserved_low: [u32; 4],
}

const _: () = assert!(size_of::<CodedBufferSegment>() == 48);

pub(super) type MessageCallback = Option<unsafe extern "C" fn(*mut c_void, *const c_char)>;

struct Libraries {
    va: Library,
    drm: Library,
}

macro_rules! api {
    ($($field:ident = $library:ident $symbol:literal: fn($($argument:ty),*) -> $result:ty;)*) => {
        /// libva's functions. The libraries stay loaded: drivers leave threads and thread-local
        /// destructors behind.
        pub(super) struct Api {
            $(pub(super) $field: unsafe extern "C" fn($($argument),*) -> $result,)*
            _libraries: Libraries,
        }

        impl Api {
            fn load() -> Result<Self, libloading::Error> {
                // SAFETY: loading libva runs no more than its own initializers.
                let libraries =
                    unsafe { Libraries { va: Library::new("libva.so.2")?, drm: Library::new("libva-drm.so.2")? } };
                Ok(Self {
                    // SAFETY: the signatures are those of the 2.x ABI, which the file name promises.
                    $($field: unsafe { *libraries.$library.get($symbol)? },)*
                    _libraries: libraries,
                })
            }
        }
    };
}

api! {
    get_display_drm = drm b"vaGetDisplayDRM\0": fn(c_int) -> VaDisplay;
    set_error_callback = va b"vaSetErrorCallback\0": fn(VaDisplay, MessageCallback, *mut c_void) -> MessageCallback;
    set_info_callback = va b"vaSetInfoCallback\0": fn(VaDisplay, MessageCallback, *mut c_void) -> MessageCallback;
    initialize = va b"vaInitialize\0": fn(VaDisplay, *mut c_int, *mut c_int) -> VaStatus;
    terminate = va b"vaTerminate\0": fn(VaDisplay) -> VaStatus;
    error_text = va b"vaErrorStr\0": fn(VaStatus) -> *const c_char;
    max_num_entrypoints = va b"vaMaxNumEntrypoints\0": fn(VaDisplay) -> c_int;
    query_config_entrypoints = va b"vaQueryConfigEntrypoints\0":
        fn(VaDisplay, c_int, *mut c_int, *mut c_int) -> VaStatus;
    get_config_attributes = va b"vaGetConfigAttributes\0":
        fn(VaDisplay, c_int, c_int, *mut ConfigAttrib, c_int) -> VaStatus;
    create_config = va b"vaCreateConfig\0":
        fn(VaDisplay, c_int, c_int, *mut ConfigAttrib, c_int, *mut VaId) -> VaStatus;
    destroy_config = va b"vaDestroyConfig\0": fn(VaDisplay, VaId) -> VaStatus;
    create_surfaces = va b"vaCreateSurfaces\0":
        fn(VaDisplay, c_uint, c_uint, c_uint, *mut VaId, c_uint, *mut c_void, c_uint) -> VaStatus;
    destroy_surfaces = va b"vaDestroySurfaces\0": fn(VaDisplay, *mut VaId, c_int) -> VaStatus;
    create_context = va b"vaCreateContext\0":
        fn(VaDisplay, VaId, c_int, c_int, c_int, *mut VaId, c_int, *mut VaId) -> VaStatus;
    destroy_context = va b"vaDestroyContext\0": fn(VaDisplay, VaId) -> VaStatus;
    create_buffer = va b"vaCreateBuffer\0":
        fn(VaDisplay, VaId, c_int, c_uint, c_uint, *mut c_void, *mut VaId) -> VaStatus;
    destroy_buffer = va b"vaDestroyBuffer\0": fn(VaDisplay, VaId) -> VaStatus;
    map_buffer = va b"vaMapBuffer\0": fn(VaDisplay, VaId, *mut *mut c_void) -> VaStatus;
    unmap_buffer = va b"vaUnmapBuffer\0": fn(VaDisplay, VaId) -> VaStatus;
    create_image = va b"vaCreateImage\0": fn(VaDisplay, *mut ImageFormat, c_int, c_int, *mut Image) -> VaStatus;
    destroy_image = va b"vaDestroyImage\0": fn(VaDisplay, VaId) -> VaStatus;
    put_image = va b"vaPutImage\0":
        fn(VaDisplay, VaId, VaId, c_int, c_int, c_uint, c_uint, c_int, c_int, c_uint, c_uint) -> VaStatus;
    begin_picture = va b"vaBeginPicture\0": fn(VaDisplay, VaId, VaId) -> VaStatus;
    render_picture = va b"vaRenderPicture\0": fn(VaDisplay, VaId, *mut VaId, c_int) -> VaStatus;
    end_picture = va b"vaEndPicture\0": fn(VaDisplay, VaId) -> VaStatus;
    sync_surface = va b"vaSyncSurface\0": fn(VaDisplay, VaId) -> VaStatus;
}

/// libva, loaded once for the life of the process.
pub(super) fn api() -> Result<&'static Api, &'static str> {
    static API: OnceLock<Result<Api, String>> = OnceLock::new();
    API.get_or_init(|| Api::load().map_err(|error| error.to_string())).as_ref().map_err(String::as_str)
}
