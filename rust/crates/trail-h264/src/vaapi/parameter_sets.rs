//! The parameter sets of the stream the GPU encodes: Main profile, one reference, no reordering, so
//! a decoder shows each picture as soon as it has it.

/// Both counters in a slice header have this many bits.
pub(super) const COUNTER_BITS: u32 = 8;
pub(super) const INITIAL_QP: u8 = 26;

const PROFILE_MAIN: u32 = 77;
const START_CODE: [u8; 4] = [0, 0, 0, 1];

/// What the sequence parameter set says about the stream. Sizes are in pixels and even.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Sequence {
    pub(super) width: usize,
    pub(super) height: usize,
    pub(super) frame_rate: u32,
    pub(super) level: u8,
}

impl Sequence {
    pub(super) fn new(width: usize, height: usize, frame_rate: u32, maximum_bit_rate: u32) -> Self {
        let level = level(width.div_ceil(16) * height.div_ceil(16), frame_rate, maximum_bit_rate);
        Self { width, height, frame_rate, level }
    }

    pub(super) fn macroblocks(&self) -> (usize, usize) {
        (self.width.div_ceil(16), self.height.div_ceil(16))
    }

    /// The right and bottom crop, in chroma samples.
    pub(super) fn crop(&self) -> (usize, usize) {
        let (columns, rows) = self.macroblocks();
        ((columns * 16 - self.width) / 2, (rows * 16 - self.height) / 2)
    }

    /// The sequence and picture parameter sets in Annex B framing.
    pub(super) fn parameter_sets(&self) -> Vec<u8> {
        let mut output = Vec::new();
        append_unit(&mut output, 0x67, &self.sequence_set());
        append_unit(&mut output, 0x68, &picture_set());
        output
    }

    fn sequence_set(&self) -> Vec<u8> {
        let (columns, rows) = self.macroblocks();
        let mut bits = BitWriter::default();
        bits.fixed(PROFILE_MAIN, 8);
        bits.fixed(0x40, 8); // constraint_set1_flag: what the Main profile decodes
        bits.fixed(self.level.into(), 8);
        bits.unsigned(0); // seq_parameter_set_id
        bits.unsigned(COUNTER_BITS - 4); // log2_max_frame_num_minus4
        bits.unsigned(0); // pic_order_cnt_type
        bits.unsigned(COUNTER_BITS - 4); // log2_max_pic_order_cnt_lsb_minus4
        bits.unsigned(1); // max_num_ref_frames
        bits.flag(false); // gaps_in_frame_num_value_allowed_flag
        bits.unsigned(columns as u32 - 1);
        bits.unsigned(rows as u32 - 1);
        bits.flag(true); // frame_mbs_only_flag
        bits.flag(true); // direct_8x8_inference_flag
        let (right, bottom) = self.crop();
        let cropped = right > 0 || bottom > 0;
        bits.flag(cropped);
        if cropped {
            for offset in [0, right, 0, bottom] {
                bits.unsigned(offset as u32);
            }
        }
        bits.flag(true); // vui_parameters_present_flag
        bits.flag(false); // aspect_ratio_info_present_flag
        bits.flag(false); // overscan_info_present_flag
        bits.flag(true); // video_signal_type_present_flag
        bits.fixed(5, 3); // video_format: unspecified
        bits.flag(false); // video_full_range_flag
        bits.flag(true); // colour_description_present_flag
        for _primaries_transfer_and_matrix in 0..3 {
            bits.fixed(1, 8); // BT.709
        }
        bits.flag(false); // chroma_loc_info_present_flag
        bits.flag(true); // timing_info_present_flag
        bits.fixed(1, 32); // num_units_in_tick
        bits.fixed(self.time_scale(), 32);
        bits.flag(false); // fixed_frame_rate_flag: frames come when the screen changes
        bits.flag(false); // nal_hrd_parameters_present_flag
        bits.flag(false); // vcl_hrd_parameters_present_flag
        bits.flag(false); // pic_struct_present_flag
        bits.flag(true); // bitstream_restriction_flag
        bits.flag(true); // motion_vectors_over_pic_boundaries_flag
        bits.unsigned(0); // max_bytes_per_pic_denom: no limit
        bits.unsigned(0); // max_bits_per_mb_denom: no limit
        bits.unsigned(15); // log2_max_mv_length_horizontal
        bits.unsigned(15); // log2_max_mv_length_vertical
        bits.unsigned(0); // max_num_reorder_frames
        bits.unsigned(1); // max_dec_frame_buffering
        bits.finish()
    }

    /// A frame lasts two ticks.
    pub(super) fn time_scale(&self) -> u32 {
        self.frame_rate.saturating_mul(2)
    }
}

fn picture_set() -> Vec<u8> {
    let mut bits = BitWriter::default();
    bits.unsigned(0); // pic_parameter_set_id
    bits.unsigned(0); // seq_parameter_set_id
    bits.flag(true); // entropy_coding_mode_flag: CABAC
    bits.flag(false); // bottom_field_pic_order_in_frame_present_flag
    bits.unsigned(0); // num_slice_groups_minus1
    bits.unsigned(0); // num_ref_idx_l0_default_active_minus1
    bits.unsigned(0); // num_ref_idx_l1_default_active_minus1
    bits.flag(false); // weighted_pred_flag
    bits.fixed(0, 2); // weighted_bipred_idc
    bits.unsigned(0); // pic_init_qp_minus26, signed: zero is written the same
    bits.unsigned(0); // pic_init_qs_minus26
    bits.unsigned(0); // chroma_qp_index_offset
    bits.flag(true); // deblocking_filter_control_present_flag
    bits.flag(false); // constrained_intra_pred_flag
    bits.flag(false); // redundant_pic_cnt_present_flag
    bits.finish()
}

/// Table A-1: `level_idc`, macroblocks per second, macroblocks per frame and kilobits per second.
const LEVELS: [(u8, u64, u64, u64); 13] = [
    (20, 11_880, 396, 2_000),
    (21, 19_800, 792, 4_000),
    (22, 20_250, 1_620, 4_000),
    (30, 40_500, 1_620, 10_000),
    (31, 108_000, 3_600, 14_000),
    (32, 216_000, 5_120, 20_000),
    (40, 245_760, 8_192, 20_000),
    (41, 245_760, 8_192, 50_000),
    (42, 522_240, 8_704, 50_000),
    (50, 589_824, 22_080, 135_000),
    (51, 983_040, 36_864, 240_000),
    (52, 2_073_600, 36_864, 240_000),
    (62, 16_711_680, 139_264, 800_000),
];

fn level(macroblocks: usize, frame_rate: u32, bit_rate: u32) -> u8 {
    let size = macroblocks as u64;
    let fits = |(_, rate, frame, kilobits): &&(u8, u64, u64, u64)| {
        size * u64::from(frame_rate) <= *rate && size <= *frame && u64::from(bit_rate) <= kilobits * 1_000
    };
    LEVELS.iter().find(fits).unwrap_or(&LEVELS[LEVELS.len() - 1]).0
}

/// Appends a NAL unit, breaking up what would read as a start code.
fn append_unit(output: &mut Vec<u8>, header: u8, content: &[u8]) {
    output.extend_from_slice(&START_CODE);
    output.push(header);
    let mut zeros = 0;
    for byte in content {
        if zeros == 2 && *byte <= 3 {
            output.push(3);
            zeros = 0;
        }
        output.push(*byte);
        zeros = if *byte == 0 { zeros + 1 } else { 0 };
    }
}

#[derive(Default)]
struct BitWriter {
    bytes: Vec<u8>,
    used: u32,
}

impl BitWriter {
    fn flag(&mut self, value: bool) {
        if self.used.is_multiple_of(8) {
            self.bytes.push(0);
        }
        if let Some(last) = self.bytes.last_mut() {
            *last |= u8::from(value) << (7 - self.used % 8);
        }
        self.used += 1;
    }

    fn fixed(&mut self, value: u32, bits: u32) {
        for bit in (0..bits).rev() {
            self.flag(value >> bit & 1 == 1);
        }
    }

    /// Unsigned Exp-Golomb.
    fn unsigned(&mut self, value: u32) {
        let coded = value + 1;
        let bits = 32 - coded.leading_zeros();
        self.fixed(0, bits - 1);
        self.fixed(coded, bits);
    }

    /// Ends with the stop bit; the rest of the last byte is zeros.
    fn finish(mut self) -> Vec<u8> {
        self.flag(true);
        self.bytes
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_are_written_as_exp_golomb_and_start_codes_are_broken_up() {
        let mut bits = BitWriter::default();
        for value in [0, 1, 2, 3] {
            bits.unsigned(value);
        }
        // 1 010 011 00100, then the stop bit.
        assert_eq!(bits.finish(), [0b1010_0110, 0b0100_1000]);

        let mut output = Vec::new();
        append_unit(&mut output, 0x67, &[0, 0, 1, 0, 0, 0, 9]);
        assert_eq!(output, [0, 0, 0, 1, 0x67, 0, 0, 3, 1, 0, 0, 3, 0, 9]);
    }

    #[test]
    fn a_phone_screen_is_cropped_to_its_size_at_the_level_it_needs() {
        let sequence = Sequence::new(720, 1_600, 60, 8_000_000);
        assert_eq!((sequence.macroblocks(), sequence.crop(), sequence.level), ((45, 100), (0, 0), 42));
        let sequence = Sequence::new(738, 1_598, 30, 8_000_000);
        assert_eq!((sequence.macroblocks(), sequence.crop(), sequence.level), ((47, 100), (7, 1), 32));
    }
}
