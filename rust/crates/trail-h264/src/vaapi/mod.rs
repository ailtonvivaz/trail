//! The GPU's encoder, through VA-API.

mod display;
mod parameter_sets;
mod sys;

use std::path::PathBuf;

use trail_android_stream::H264EncoderConfiguration;
use trail_base::TrailResult;

use crate::color::{Chroma, Planes, convert};
use crate::picture::Pixels;
use crate::worker::{Engine, encoder_failure};
use display::{Display, unavailable};
use parameter_sets::{COUNTER_BITS, INITIAL_QP, Sequence};
use sys::{ConfigAttrib, Image, PictureH264, Plain, VaId};

const FIRST_RENDER_NODE: u32 = 128;
const RENDER_NODES: u32 = 8;
/// The rate the encoder may reach for a moment is one and a half times the average.
const TARGET_PERCENTAGE: u32 = 66;
const RATE_WINDOW_MILLISECONDS: u32 = 1_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RateControl {
    Variable,
    Constant,
    /// No bit rate: every picture has the same quality.
    Quality,
}

impl RateControl {
    fn best_of(supported: u32) -> Option<Self> {
        [Self::Variable, Self::Constant, Self::Quality].into_iter().find(|mode| supported & mode.flag() != 0)
    }

    fn flag(self) -> u32 {
        match self {
            Self::Variable => sys::RC_VBR,
            Self::Constant => sys::RC_CBR,
            Self::Quality => sys::RC_CQP,
        }
    }

    /// The most bits per second for this average.
    fn maximum(self, average: u32) -> u32 {
        match self {
            Self::Variable => average.saturating_add(average / 2),
            Self::Constant | Self::Quality => average,
        }
    }
}

/// What lives on the display. Fields that were not made yet are `None`, so a session that failed to
/// open takes down exactly what it has.
struct Session {
    display: Display,
    config: Option<VaId>,
    surfaces: Option<[VaId; 3]>,
    context: Option<VaId>,
    coded_buffer: Option<VaId>,
    image: Option<Image>,
}

impl Drop for Session {
    fn drop(&mut self) {
        if let Some(image) = &self.image {
            self.display.destroy_image(image);
        }
        if let Some(buffer) = self.coded_buffer {
            self.display.destroy_buffer(buffer);
        }
        if let Some(context) = self.context {
            self.display.destroy_context(context);
        }
        if let Some(surfaces) = &mut self.surfaces {
            self.display.destroy_surfaces(surfaces);
        }
        if let Some(config) = self.config {
            self.display.destroy_config(config);
        }
    }
}

pub(crate) struct VaapiEngine {
    session: Session,
    context: VaId,
    coded_buffer: VaId,
    image: Image,
    input: VaId,
    /// The encoder's own copy of the last two pictures: one is written while the other is read.
    reconstructed: [VaId; 2],
    rate_control: RateControl,
    packs_parameter_sets: bool,
    configuration: H264EncoderConfiguration,
    sequence: Sequence,
    parameter_sets: Vec<u8>,
    /// Pictures since the last IDR one, that one included; zero asks for an IDR picture.
    position: u32,
    idr_pictures: u16,
    rate_changed: bool,
}

impl VaapiEngine {
    /// `width` and `height` are even.
    pub(crate) fn open(width: usize, height: usize, configuration: &H264EncoderConfiguration) -> TrailResult<Self> {
        let nodes = (FIRST_RENDER_NODE..FIRST_RENDER_NODE + RENDER_NODES)
            .map(|number| PathBuf::from(format!("/dev/dri/renderD{number}")))
            .filter(|node| node.exists());
        let mut last_error = unavailable("This computer has no GPU render node.");
        for node in nodes {
            match Display::open(&node).and_then(|display| Self::on(display, width, height, configuration)) {
                Ok(engine) => return Ok(engine),
                Err(error) => last_error = error.detail("renderNode", node.to_string_lossy()),
            }
        }
        Err(last_error)
    }

    fn on(
        display: Display,
        width: usize,
        height: usize,
        configuration: &H264EncoderConfiguration,
    ) -> TrailResult<Self> {
        let mut session =
            Session { display, config: None, surfaces: None, context: None, coded_buffer: None, image: None };
        let display = &session.display;
        let profile = sys::PROFILE_H264_MAIN;
        let entrypoints = display.entrypoints(profile)?;
        let entrypoint = [sys::ENTRYPOINT_ENC_SLICE, sys::ENTRYPOINT_ENC_SLICE_LOW_POWER]
            .into_iter()
            .find(|wanted| entrypoints.contains(wanted))
            .ok_or_else(|| unavailable("The GPU's driver does not encode H.264."))?;
        let kinds = [sys::ATTRIB_RT_FORMAT, sys::ATTRIB_RATE_CONTROL, sys::ATTRIB_ENC_PACKED_HEADERS];
        let [formats, rate_controls, packed_headers] = display.attributes(profile, entrypoint, kinds)?;
        if formats & sys::RT_FORMAT_YUV420 == 0 {
            return Err(unavailable("The GPU's driver does not encode 8-bit 4:2:0 pictures."));
        }
        let rate_control = RateControl::best_of(rate_controls)
            .ok_or_else(|| unavailable("The GPU's driver has no rate control Trail uses."))?;
        let packs_parameter_sets = packed_headers & sys::PACKED_HEADER_SEQUENCE != 0;

        let mut attributes = vec![
            ConfigAttrib { kind: sys::ATTRIB_RT_FORMAT, value: sys::RT_FORMAT_YUV420 },
            ConfigAttrib { kind: sys::ATTRIB_RATE_CONTROL, value: rate_control.flag() },
        ];
        if packs_parameter_sets {
            attributes.push(ConfigAttrib { kind: sys::ATTRIB_ENC_PACKED_HEADERS, value: sys::PACKED_HEADER_SEQUENCE });
        }
        let config = display.create_config(profile, entrypoint, &mut attributes)?;
        session.config = Some(config);

        let sequence = Sequence::new(
            width,
            height,
            configuration.target_frame_rate,
            rate_control.maximum(configuration.average_bit_rate),
        );
        let (columns, rows) = sequence.macroblocks();
        let (coded_width, coded_height) = (columns * 16, rows * 16);
        let mut surfaces = session.display.create_surfaces::<3>(coded_width, coded_height)?;
        session.surfaces = Some(surfaces);
        let context = session.display.create_context(config, coded_width, coded_height, &mut surfaces)?;
        session.context = Some(context);
        // No picture is larger than twice its raw samples.
        let coded_buffer = session.display.create_coded_buffer(context, coded_width * coded_height * 3 + 65_536)?;
        session.coded_buffer = Some(coded_buffer);
        let image = session.display.create_nv12_image(coded_width, coded_height)?;
        session.image = Some(image);

        let [input, reconstructed @ ..] = surfaces;
        Ok(Self {
            session,
            context,
            coded_buffer,
            image,
            input,
            reconstructed,
            rate_control,
            packs_parameter_sets,
            configuration: *configuration,
            sequence,
            parameter_sets: sequence.parameter_sets(),
            position: 0,
            idr_pictures: 0,
            rate_changed: false,
        })
    }

    fn upload(&self, pixels: &Pixels) -> TrailResult<()> {
        let (columns, rows) = self.sequence.macroblocks();
        let (width, height) = (columns * 16, rows * 16);
        let (luma_stride, stride) = (self.image.pitches[0] as usize, self.image.pitches[1] as usize);
        let (luma_offset, chroma_offset) = (self.image.offsets[0] as usize, self.image.offsets[1] as usize);
        let mut fits = false;
        self.session.display.write_image(&self.image, |memory| {
            fits = luma_stride >= width
                && stride >= width
                && luma_offset + luma_stride * height <= chroma_offset
                && chroma_offset + stride * (height / 2) <= memory.len();
            if fits {
                let (luma, chroma) = memory.split_at_mut(chroma_offset);
                let chroma = Chroma::Interleaved { plane: chroma, stride };
                let luma = &mut luma[luma_offset..];
                convert(pixels.even_part(), &mut Planes { luma, luma_stride, chroma, width, height });
            }
        })?;
        if !fits {
            return Err(encoder_failure("The GPU's driver lent an image with an unexpected layout."));
        }
        self.session.display.put_image(&self.image, self.input)
    }

    /// Encodes what was uploaded and appends it to `output`.
    fn encode_uploaded(&mut self, output: &mut Vec<u8>) -> TrailResult<()> {
        let idr = self.position == 0;
        let mut buffers = ParameterBuffers { session: &self.session, context: self.context, ids: Vec::new() };
        if idr {
            buffers.push(sys::BUFFER_ENC_SEQUENCE, &self.sequence_parameters())?;
        }
        if (idr || self.rate_changed) && self.rate_control != RateControl::Quality {
            self.push_rate_control(&mut buffers)?;
        }
        buffers.push(sys::BUFFER_ENC_PICTURE, &self.picture_parameters())?;
        if idr && self.packs_parameter_sets {
            let parameters = sys::PackedHeaderParameters {
                kind: sys::PACKED_HEADER_SEQUENCE,
                bit_length: self.parameter_sets.len() as u32 * 8,
                has_emulation_bytes: 1,
                ..Plain::zeroed()
            };
            buffers.push(sys::BUFFER_ENC_PACKED_HEADER, &parameters)?;
            let data = &self.parameter_sets;
            let id = self.session.display.create_data(self.context, sys::BUFFER_ENC_PACKED_HEADER_DATA, data)?;
            buffers.ids.push(id);
        }
        buffers.push(sys::BUFFER_ENC_SLICE, &self.slice_parameters())?;
        self.session.display.render(self.context, self.input, &mut buffers.ids)?;
        drop(buffers);

        let start = output.len();
        let flags = self.session.display.read_coded_buffer(self.coded_buffer, output)?;
        if flags & (sys::CODED_SLICE_OVERFLOW | sys::CODED_BAD_BITSTREAM) != 0 || output.len() == start {
            return Err(encoder_failure("The GPU answered a picture that is not whole.")
                .detail("status", format!("{flags:#x}")));
        }
        // A driver that takes no packed headers may leave them out.
        if idr && !has_sequence_set(&output[start..]) {
            output.splice(start..start, self.parameter_sets.iter().copied());
        }
        Ok(())
    }

    fn sequence_parameters(&self) -> sys::SequenceParameters {
        let (columns, rows) = self.sequence.macroblocks();
        let (right, bottom) = self.sequence.crop();
        let interval = self.configuration.maximum_key_frame_interval;
        sys::SequenceParameters {
            level_idc: self.sequence.level,
            intra_period: interval,
            intra_idr_period: interval,
            ip_period: 1,
            bits_per_second: match self.rate_control {
                RateControl::Quality => 0,
                RateControl::Variable | RateControl::Constant => self.configuration.average_bit_rate,
            },
            max_num_ref_frames: 1,
            picture_width_in_mbs: columns as u16,
            picture_height_in_mbs: rows as u16,
            // chroma_format_idc, frame_mbs_only_flag, direct_8x8_inference_flag, the two counters.
            seq_fields: 1 | 1 << 2 | 1 << 5 | (COUNTER_BITS - 4) << 6 | (COUNTER_BITS - 4) << 12,
            frame_cropping_flag: u8::from(right > 0 || bottom > 0),
            frame_crop_right_offset: right as u32,
            frame_crop_bottom_offset: bottom as u32,
            vui_parameters_present_flag: 1,
            // timing_info, bitstream_restriction, both vector lengths, vectors over the boundaries.
            vui_fields: 1 << 1 | 1 << 2 | 15 << 3 | 15 << 8 | 1 << 15,
            num_units_in_tick: 1,
            time_scale: self.sequence.time_scale(),
            ..Plain::zeroed()
        }
    }

    fn push_rate_control(&self, buffers: &mut ParameterBuffers<'_>) -> TrailResult<()> {
        let maximum = self.rate_control.maximum(self.configuration.average_bit_rate);
        let rate = sys::MiscRateControl {
            kind: sys::MISC_RATE_CONTROL,
            bits_per_second: maximum,
            target_percentage: if self.rate_control == RateControl::Variable { TARGET_PERCENTAGE } else { 100 },
            window_size: RATE_WINDOW_MILLISECONDS,
            rc_flags: 1 << 1 | 1 << 2, // no skipped frames, no stuffing
            ..Plain::zeroed()
        };
        let buffer = sys::MiscHrd {
            kind: sys::MISC_HRD,
            initial_buffer_fullness: maximum / 4 * 3,
            buffer_size: maximum,
            ..Plain::zeroed()
        };
        let frame_rate = sys::MiscFrameRate {
            kind: sys::MISC_FRAME_RATE,
            framerate: 1 << 16 | self.configuration.target_frame_rate.min(u16::MAX.into()),
            ..Plain::zeroed()
        };
        buffers.push(sys::BUFFER_ENC_MISC, &rate)?;
        buffers.push(sys::BUFFER_ENC_MISC, &buffer)?;
        buffers.push(sys::BUFFER_ENC_MISC, &frame_rate)
    }

    /// The picture this many places after the IDR one, as a reference.
    fn picture(&self, position: u32) -> PictureH264 {
        let order = position.wrapping_mul(2) as i32;
        PictureH264 {
            picture_id: self.reconstructed[position as usize % 2],
            frame_idx: counter(position),
            flags: sys::PICTURE_SHORT_TERM_REFERENCE,
            top_field_order_cnt: order,
            bottom_field_order_cnt: order,
            ..Plain::zeroed()
        }
    }

    fn picture_parameters(&self) -> sys::PictureParameters {
        let idr = self.position == 0;
        let mut reference_frames = [no_picture(); 16];
        if !idr {
            reference_frames[0] = self.picture(self.position - 1);
        }
        sys::PictureParameters {
            current: PictureH264 { flags: 0, ..self.picture(self.position) },
            reference_frames,
            coded_buffer: self.coded_buffer,
            frame_num: counter(self.position) as u16,
            pic_init_qp: INITIAL_QP,
            // idr_pic_flag, reference_pic_flag, entropy_coding_mode_flag, deblocking control.
            pic_fields: u32::from(idr) | 1 << 1 | 1 << 3 | 1 << 9,
            ..Plain::zeroed()
        }
    }

    fn slice_parameters(&self) -> sys::SliceParameters {
        const P_SLICE: u8 = 0;
        const I_SLICE: u8 = 2;
        let idr = self.position == 0;
        let (columns, rows) = self.sequence.macroblocks();
        let mut references = [no_picture(); 32];
        if !idr {
            references[0] = self.picture(self.position - 1);
        }
        sys::SliceParameters {
            num_macroblocks: (columns * rows) as u32,
            macroblock_info: sys::INVALID_ID,
            slice_type: if idr { I_SLICE } else { P_SLICE },
            // Two IDR pictures in a row must not have the same one.
            idr_pic_id: self.idr_pictures % 2,
            pic_order_cnt_lsb: counter(self.position.wrapping_mul(2)) as u16,
            ref_pic_list0: references,
            ref_pic_list1: [no_picture(); 32],
            ..Plain::zeroed()
        }
    }
}

impl Engine for VaapiEngine {
    fn encode(
        &mut self,
        pixels: &Pixels,
        _frame_index: u64,
        force_keyframe: bool,
        output: &mut Vec<u8>,
    ) -> TrailResult<()> {
        if force_keyframe || self.position >= self.configuration.maximum_key_frame_interval {
            self.position = 0;
        }
        if let Err(error) = self.upload(pixels).and_then(|()| self.encode_uploaded(output)) {
            // What the driver kept as the reference is unknown: the next picture needs none.
            self.position = 0;
            return Err(error);
        }
        if self.position == 0 {
            self.idr_pictures = self.idr_pictures.wrapping_add(1);
        }
        self.position += 1;
        self.rate_changed = false;
        Ok(())
    }

    fn change_bit_rate(&mut self, average_bit_rate: u32) -> TrailResult<()> {
        self.configuration.average_bit_rate = average_bit_rate;
        self.rate_changed = true;
        Ok(())
    }
}

/// The parameter buffers of one picture, destroyed when it is done.
struct ParameterBuffers<'a> {
    session: &'a Session,
    context: VaId,
    ids: Vec<VaId>,
}

impl ParameterBuffers<'_> {
    fn push<T: Plain>(&mut self, kind: std::ffi::c_int, value: &T) -> TrailResult<()> {
        self.ids.push(self.session.display.create_parameters(self.context, kind, value)?);
        Ok(())
    }
}

impl Drop for ParameterBuffers<'_> {
    fn drop(&mut self) {
        for id in &self.ids {
            self.session.display.destroy_buffer(*id);
        }
    }
}

fn no_picture() -> PictureH264 {
    PictureH264 { picture_id: sys::INVALID_ID, flags: sys::PICTURE_INVALID, ..Plain::zeroed() }
}

/// A counter as the slice header carries it.
fn counter(value: u32) -> u32 {
    value % (1 << COUNTER_BITS)
}

/// Whether a sequence parameter set comes before the picture.
fn has_sequence_set(encoded: &[u8]) -> bool {
    let units = encoded.windows(4).filter(|bytes| bytes[..3] == [0, 0, 1]).map(|bytes| bytes[3] & 0x1F);
    units.take_while(|kind| !(1..=5).contains(kind)).any(|kind| kind == 7)
}
