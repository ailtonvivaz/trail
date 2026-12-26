//! AVCC access units and the `avcC` record a decoder is configured with.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

const MAXIMUM_DECODER_CONFIGURATION_BYTES: usize = 1_048_576;

pub struct H264AVCCAccessUnit;

impl H264AVCCAccessUnit {
    /// Whether a NAL unit of the access unit is an IDR picture. A malformed unit is not.
    pub fn contains_idr(payload: &[u8], nal_unit_header_length: usize) -> bool {
        if !matches!(nal_unit_header_length, 1 | 2 | 4) {
            return false;
        }
        let mut rest = payload;
        while let Some((header, body)) = rest.split_at_checked(nal_unit_header_length) {
            let length = header.iter().fold(0usize, |length, byte| (length << 8) | usize::from(*byte));
            let Some((unit, after)) = body.split_at_checked(length).filter(|_| length > 0) else { return false };
            if unit[0] & 0x1F == 5 {
                return true;
            }
            rest = after;
        }
        false
    }
}

pub struct H264AVCCBuilder;

impl H264AVCCBuilder {
    /// Builds the record from raw parameter sets. Only for the profiles whose record needs nothing
    /// beyond them.
    pub fn decoder_configuration(parameter_sets: &[Vec<u8>], nal_unit_header_length: usize) -> TrailResult<Vec<u8>> {
        let of_type = |kind: u8| -> Vec<&Vec<u8>> {
            parameter_sets.iter().filter(|set| set.first().is_some_and(|header| header & 0x1F == kind)).collect()
        };
        let sequence = of_type(7);
        let picture = of_type(8);
        let first = sequence.first().filter(|first| first.len() >= 4);
        let Some(first) = first.filter(|_| {
            !picture.is_empty()
                && sequence.len() <= 31
                && picture.len() <= 255
                && matches!(nal_unit_header_length, 1 | 2 | 4)
                && parameter_sets.iter().all(|set| set.len() <= usize::from(u16::MAX))
        }) else {
            return Err(invalid_configuration("The H.264 parameter sets cannot form a bounded avcC record."));
        };
        if profile_uses_extended_syntax(first[1]) {
            return Err(invalid_configuration(
                "A High-profile H.264 stream requires the complete avcC atom from its format description.",
            ));
        }
        let size = sequence.iter().fold(7, |size, set| size + 2 + set.len())
            + picture.iter().fold(1, |size, set| size + 2 + set.len());
        if size > MAXIMUM_DECODER_CONFIGURATION_BYTES {
            return Err(invalid_configuration("The H.264 parameter sets exceed the bounded avcC configuration size."));
        }

        let mut result = Vec::with_capacity(size);
        result.extend_from_slice(&[1, first[1], first[2], first[3]]);
        result.push(0xFC | (nal_unit_header_length - 1) as u8);
        result.push(0xE0 | sequence.len() as u8);
        for set in &sequence {
            append_length_and_bytes(set, &mut result);
        }
        result.push(picture.len() as u8);
        for set in &picture {
            append_length_and_bytes(set, &mut result);
        }
        Self::validate_decoder_configuration(&result)?;
        Ok(result)
    }

    pub(crate) fn validate_decoder_configuration(data: &[u8]) -> TrailResult<()> {
        if data.len() < 7 || data.len() > MAXIMUM_DECODER_CONFIGURATION_BYTES {
            return Err(invalid_configuration("The H.264 avcC atom is empty, truncated, or oversized.")
                .detail("bytes", data.len().to_string()));
        }
        let mut cursor = Cursor { bytes: data };
        if cursor.byte()? != 1 {
            return Err(invalid_configuration("The H.264 avcC atom has an unsupported version."));
        }
        let profile = cursor.byte()?;
        let profile_compatibility = cursor.byte()?;
        let level = cursor.byte()?;

        let length_size = cursor.byte()?;
        if length_size & 0xFC != 0xFC {
            return Err(invalid_configuration("The H.264 avcC NAL-length field has invalid reserved bits."));
        }
        if length_size & 0x03 == 2 {
            return Err(invalid_configuration("The H.264 avcC atom declares a three-byte NAL length."));
        }

        let sequence_count = cursor.byte()?;
        if sequence_count & 0xE0 != 0xE0 {
            return Err(invalid_configuration("The H.264 avcC SPS-count field has invalid reserved bits."));
        }
        let sequence_count = sequence_count & 0x1F;
        if sequence_count == 0 {
            return Err(invalid_configuration("The H.264 avcC atom does not contain an SPS."));
        }
        let first = cursor.nal_unit(7)?;
        for _ in 1..sequence_count {
            cursor.nal_unit(7)?;
        }

        let picture_count = cursor.byte()?;
        if picture_count == 0 {
            return Err(invalid_configuration("The H.264 avcC atom does not contain a PPS."));
        }
        for _ in 0..picture_count {
            cursor.nal_unit(8)?;
        }

        if first.len() < 4 || first[1..4] != [profile, profile_compatibility, level] {
            return Err(invalid_configuration("The H.264 avcC profile fields do not match its first SPS."));
        }

        if profile_uses_extended_syntax(profile) {
            let chroma_format = cursor.byte()?;
            let bit_depth_luma = cursor.byte()?;
            let bit_depth_chroma = cursor.byte()?;
            if chroma_format & 0xFC != 0xFC || bit_depth_luma & 0xF8 != 0xF8 || bit_depth_chroma & 0xF8 != 0xF8 {
                return Err(invalid_configuration("The High-profile H.264 avcC extension has invalid reserved bits."));
            }
            for _ in 0..cursor.byte()? {
                cursor.nal_unit(13)?;
            }
        }

        if !cursor.bytes.is_empty() {
            return Err(invalid_configuration("The H.264 avcC atom contains unparsed trailing bytes."));
        }
        Ok(())
    }
}

struct Cursor<'a> {
    bytes: &'a [u8],
}

impl<'a> Cursor<'a> {
    fn byte(&mut self) -> TrailResult<u8> {
        let Some((first, rest)) = self.bytes.split_first() else {
            return Err(invalid_configuration("The H.264 avcC atom ended before all fields were present."));
        };
        self.bytes = rest;
        Ok(*first)
    }

    fn nal_unit(&mut self, expected_type: u8) -> TrailResult<&'a [u8]> {
        let length = usize::from(u16::from_be_bytes([self.byte()?, self.byte()?]));
        let Some((unit, rest)) = self.bytes.split_at_checked(length).filter(|_| length > 0) else {
            return Err(invalid_configuration("The H.264 avcC atom contains a truncated parameter set."));
        };
        self.bytes = rest;
        if unit[0] & 0x1F != expected_type {
            return Err(invalid_configuration("The H.264 avcC atom contains an unexpected parameter-set NAL type."));
        }
        Ok(unit)
    }
}

fn profile_uses_extended_syntax(profile: u8) -> bool {
    matches!(profile, 44 | 83 | 86 | 100 | 110 | 118 | 122 | 128 | 134 | 135 | 138 | 139 | 144 | 244)
}

fn invalid_configuration(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message)
}

fn append_length_and_bytes(bytes: &[u8], destination: &mut Vec<u8>) {
    destination.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
    destination.extend_from_slice(bytes);
}

#[cfg(target_os = "macos")]
mod sample {
    use bytes::Bytes;
    use trail_android_stream::H264CompressionOutput;
    use trail_stream::ScreenStreamLimits;

    use super::*;
    use crate::h264_compression_session::video_toolbox_error;
    use crate::native::{AvccAtom, FormatDescription, Sample};

    /// The access unit of an encoded sample, copied out, with the decoder's record on a key frame.
    pub(crate) fn read_sample(sample: &Sample<'_>) -> TrailResult<H264CompressionOutput> {
        let Some(block) = sample.data() else {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "VideoToolbox returned an H.264 sample whose data is not ready.",
            )
            .retryable(true));
        };
        let length = block.len();
        if length == 0 || length > ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "VideoToolbox returned an empty or oversized H.264 sample.",
            )
            .detail("bytes", length.to_string()));
        }
        let payload = block
            .copy()
            .map_err(|status| video_toolbox_error("The H.264 AVCC access unit could not be copied.", status))?;
        let description = sample.format_description();
        let is_keyframe = is_keyframe(sample, description.as_ref(), &payload);
        let mut decoder_configuration = None;
        if is_keyframe {
            let Some(description) = &description else {
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "An H.264 IDR did not include a format description.",
                ));
            };
            decoder_configuration = Some(Bytes::from(decoder_configuration_of(description)?));
        }
        Ok(H264CompressionOutput { is_keyframe, decoder_configuration, payload: Bytes::from(payload) })
    }

    /// CoreMedia defines NotSync by key presence. Low-latency rate control can set it to false and
    /// can publish DependsOnOthers=false for a P picture, so neither value says a picture is a sync
    /// one: the NAL type does.
    fn is_keyframe(sample: &Sample<'_>, description: Option<&FormatDescription>, payload: &[u8]) -> bool {
        if sample.is_marked_not_sync() {
            return false;
        }
        let Some(description) = description else { return false };
        let first = description.parameter_set(0);
        first.status == 0 && H264AVCCAccessUnit::contains_idr(payload, first.nal_unit_header_length)
    }

    /// The record the description carries whole, or one built from its parameter sets.
    pub(crate) fn decoder_configuration_of(description: &FormatDescription) -> TrailResult<Vec<u8>> {
        match description.avcc_atom() {
            AvccAtom::Absent => {}
            AvccAtom::NotADictionary => {
                return Err(invalid_configuration(
                    "The H.264 sample-description extension atoms are not a dictionary.",
                ));
            }
            AvccAtom::NotOnePayload => {
                return Err(invalid_configuration(
                    "The H.264 sample description must contain exactly one avcC atom payload.",
                ));
            }
            AvccAtom::Payload(atom) => {
                H264AVCCBuilder::validate_decoder_configuration(&atom)?;
                return Ok(atom);
            }
        }

        let first = description.parameter_set(0);
        if first.status != 0 || first.count < 2 {
            return Err(video_toolbox_error(
                "The H.264 format description does not contain SPS/PPS parameter sets.",
                first.status,
            ));
        }
        let mut sets = Vec::with_capacity(first.count);
        for index in 0..first.count {
            let set = description.parameter_set(index);
            let Some(bytes) = set.bytes.filter(|_| set.status == 0) else {
                return Err(video_toolbox_error("An H.264 parameter set could not be read.", set.status));
            };
            sets.push(bytes);
        }
        H264AVCCBuilder::decoder_configuration(&sets, first.nal_unit_header_length)
    }
}

#[cfg(target_os = "macos")]
pub(crate) use sample::read_sample;

#[cfg(test)]
mod tests {
    use super::*;

    fn sps() -> Vec<u8> {
        vec![0x67, 0x4D, 0x00, 0x1F, 0xAC]
    }

    fn pps() -> Vec<u8> {
        vec![0x68, 0xEE, 0x3C]
    }

    fn high_profile_atom() -> Vec<u8> {
        vec![
            0x01, 0x64, 0x00, 0x1F, 0xFF, 0xE1, 0x00, 0x05, 0x67, 0x64, 0x00, 0x1F, 0xAC, 0x01, 0x00, 0x03, 0x68, 0xEE,
            0x3C, 0xFD, 0xF8, 0xF8, 0x00,
        ]
    }

    #[test]
    fn builds_a_main_profile_record_from_sps_and_pps() {
        let configuration = H264AVCCBuilder::decoder_configuration(&[sps(), pps()], 4).unwrap();

        assert_eq!(
            configuration,
            [
                0x01, 0x4D, 0x00, 0x1F, 0xFF, 0xE1, 0x00, 0x05, 0x67, 0x4D, 0x00, 0x1F, 0xAC, 0x01, 0x00, 0x03, 0x68,
                0xEE, 0x3C,
            ]
        );
        assert!(H264AVCCBuilder::decoder_configuration(&[sps()], 4).is_err());
        let high = vec![0x67, 0x64, 0x00, 0x1F, 0xAC];
        assert!(H264AVCCBuilder::decoder_configuration(&[high, pps()], 4).is_err());
    }

    #[test]
    fn accepts_a_complete_high_profile_record_and_rejects_a_truncated_one() {
        let atom = high_profile_atom();

        assert_eq!(H264AVCCBuilder::validate_decoder_configuration(&atom), Ok(()));
        assert!(H264AVCCBuilder::validate_decoder_configuration(&atom[..atom.len() - 1]).is_err());
        let mut trailing = atom;
        trailing.push(0);
        assert_eq!(
            H264AVCCBuilder::validate_decoder_configuration(&trailing).unwrap_err().message,
            "The H.264 avcC atom contains unparsed trailing bytes."
        );
    }

    #[test]
    fn classifies_access_units_by_their_nal_types() {
        let contains = |payload: &[u8]| H264AVCCAccessUnit::contains_idr(payload, 4);

        assert!(contains(&[0, 0, 0, 2, 0x65, 0x80]));
        assert!(!contains(&[0, 0, 0, 2, 0x41, 0x80]));
        assert!(contains(&[0, 0, 0, 2, 0x06, 0x01, 0, 0, 0, 2, 0x65, 0x80]));
        assert!(!contains(&[0, 0, 0, 8, 0x65]));
    }
}

#[cfg(all(test, target_os = "macos"))]
mod description_tests {
    use super::sample::decoder_configuration_of;
    use crate::native::FormatDescription;

    const ATOM: [u8; 23] = [
        0x01, 0x64, 0x00, 0x1F, 0xFF, 0xE1, 0x00, 0x05, 0x67, 0x64, 0x00, 0x1F, 0xAC, 0x01, 0x00, 0x03, 0x68, 0xEE,
        0x3C, 0xFD, 0xF8, 0xF8, 0x00,
    ];

    #[test]
    fn takes_the_complete_high_profile_atom_from_the_sample_description() {
        let description = FormatDescription::with_avcc_atom(&ATOM);

        assert_eq!(decoder_configuration_of(&description), Ok(ATOM.to_vec()));
    }

    #[test]
    fn rejects_a_truncated_atom_in_the_sample_description() {
        let description = FormatDescription::with_avcc_atom(&ATOM[..ATOM.len() - 1]);

        assert!(decoder_configuration_of(&description).is_err());
    }
}
