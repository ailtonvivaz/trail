//! The `hvcC` record (ISO/IEC 14496-15) of a stream's parameter sets.

/// `Err` for parameter sets that cannot be read.
const INVALID: i32 = -1;
const NAL_LENGTH_BYTES: u8 = 4;
const NAL_HEADER_BYTES: usize = 2;
/// `general_profile_space` to `general_level_idc`, as the SPS and the record both write them.
const PROFILE_TIER_LEVEL_BYTES: usize = 12;

/// What the parameter sets say about a stream.
pub(crate) struct HevcFormat {
    pub record: Option<Vec<u8>>,
    pub clean_aperture: (f64, f64),
    pub dimensions: (i32, i32),
}

/// `Err` is a status, for sets that cannot be read. The sets must not be empty.
pub(crate) fn hevc_format(vps: &[u8], sps: &[u8], pps: &[u8]) -> Result<HevcFormat, i32> {
    let picture = Sps::read(sps).ok_or(INVALID)?;
    let mut record = vec![1];
    record.extend_from_slice(&picture.profile_tier_level);
    // No spatial segmentation and an unknown parallelism.
    record.extend_from_slice(&[0xf0, 0x00, 0xfc]);
    record.push(0xfc | picture.chroma_format);
    record.push(0xf8 | picture.luma_depth_minus_8);
    record.push(0xf8 | picture.chroma_depth_minus_8);
    // An unknown average frame rate.
    record.extend_from_slice(&[0, 0]);
    record.push(
        ((picture.temporal_layers & 7) << 3) | (u8::from(picture.temporal_nesting) << 2) | (NAL_LENGTH_BYTES - 1),
    );
    let sets = [(32_u8, vps), (33, sps), (34, pps)];
    record.push(sets.len() as u8);
    for (kind, set) in sets {
        // Every set of the kind is in the record.
        record.push(0x80 | kind);
        record.extend_from_slice(&1_u16.to_be_bytes());
        record.extend_from_slice(&u16::try_from(set.len()).map_err(|_| INVALID)?.to_be_bytes());
        record.extend_from_slice(set);
    }
    let (width, height) = picture.visible;
    Ok(HevcFormat {
        record: Some(record),
        clean_aperture: (f64::from(width), f64::from(height)),
        dimensions: picture.coded,
    })
}

struct Sps {
    profile_tier_level: [u8; PROFILE_TIER_LEVEL_BYTES],
    temporal_layers: u8,
    temporal_nesting: bool,
    chroma_format: u8,
    luma_depth_minus_8: u8,
    chroma_depth_minus_8: u8,
    coded: (i32, i32),
    visible: (i32, i32),
}

impl Sps {
    fn read(nal: &[u8]) -> Option<Self> {
        let payload = without_emulation_prevention(nal.get(NAL_HEADER_BYTES..)?);
        let first = *payload.first()?;
        let sub_layers_minus_1 = (first >> 1) & 7;
        let profile_tier_level = *payload.get(1..)?.first_chunk()?;
        let mut bits = Bits { data: &payload, position: 8 * (1 + PROFILE_TIER_LEVEL_BYTES) };
        if sub_layers_minus_1 > 0 {
            let present: Vec<_> =
                (0..sub_layers_minus_1).map(|_| Some((bits.flag()?, bits.flag()?))).collect::<Option<_>>()?;
            bits.skip(2 * (8 - usize::from(sub_layers_minus_1)));
            for (profile, level) in present {
                bits.skip(if profile { 88 } else { 0 } + if level { 8 } else { 0 });
            }
        }
        bits.exp_golomb()?;
        let chroma_format = bits.exp_golomb()?;
        let separate_planes = chroma_format == 3 && bits.flag()?;
        let (width, height) = (bits.exp_golomb()?, bits.exp_golomb()?);
        let window = if bits.flag()? {
            [bits.exp_golomb()?, bits.exp_golomb()?, bits.exp_golomb()?, bits.exp_golomb()?]
        } else {
            [0; 4]
        };
        let (luma, chroma) = (bits.exp_golomb()?, bits.exp_golomb()?);
        if chroma_format > 3 || luma > 7 || chroma > 7 {
            return None;
        }
        let (horizontal, vertical): (u32, u32) = match chroma_format {
            1 if !separate_planes => (2, 2),
            2 if !separate_planes => (2, 1),
            _ => (1, 1),
        };
        let shown = |size: u32, unit: u32, cut: [u32; 2]| {
            size.checked_sub(cut[0].checked_add(cut[1])?.checked_mul(unit)?).and_then(|size| i32::try_from(size).ok())
        };
        Some(Self {
            profile_tier_level,
            temporal_layers: sub_layers_minus_1 + 1,
            temporal_nesting: first & 1 == 1,
            chroma_format: chroma_format as u8,
            luma_depth_minus_8: luma as u8,
            chroma_depth_minus_8: chroma as u8,
            coded: (i32::try_from(width).ok()?, i32::try_from(height).ok()?),
            visible: (
                shown(width, horizontal, [window[0], window[1]])?,
                shown(height, vertical, [window[2], window[3]])?,
            ),
        })
    }
}

/// The bytes of a NAL unit without the `03` that keeps start codes out of it.
fn without_emulation_prevention(data: &[u8]) -> Vec<u8> {
    let mut plain = Vec::with_capacity(data.len());
    let mut zeros = 0;
    for &byte in data {
        if zeros >= 2 && byte == 3 {
            zeros = 0;
            continue;
        }
        zeros = if byte == 0 { zeros + 1 } else { 0 };
        plain.push(byte);
    }
    plain
}

struct Bits<'a> {
    data: &'a [u8],
    position: usize,
}

impl Bits<'_> {
    fn flag(&mut self) -> Option<bool> {
        let byte = self.data.get(self.position / 8)?;
        let bit = byte >> (7 - self.position % 8) & 1;
        self.position += 1;
        Some(bit == 1)
    }

    fn skip(&mut self, count: usize) {
        self.position += count;
    }

    fn exp_golomb(&mut self) -> Option<u32> {
        let mut zeros = 0;
        while !self.flag()? {
            zeros += 1;
        }
        if zeros > 31 {
            return None;
        }
        let mut value: u32 = 1;
        for _ in 0..zeros {
            value = value << 1 | u32::from(self.flag()?);
        }
        Some(value - 1)
    }
}
