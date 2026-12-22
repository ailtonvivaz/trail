//! What macOS has on record for System Audio Recording and Trail's responsible app. Reading never
//! shows a prompt.
//!
//! Core Audio does not report a missing permission: creating and starting a tap succeed and every
//! buffer is zeros. There is no public API to ask either, so this reads the privacy system's own
//! answer. The responsible app is the one that started the daemon: Trail Desktop, or the terminal
//! the CLI ran in. An app whose Info.plist has no `NSAudioCaptureUsageDescription` is refused
//! without a prompt and stays not determined.

use trail_device::SystemAudioPermission;

use crate::native::audio_capture_preflight;
use trail_screen_recording::ScreenAudioSampleFormat;

pub(crate) struct SystemAudioPermissionReader;

impl SystemAudioPermissionReader {
    /// `None` when this macOS does not let Trail read it: unknown, never taken as granted or
    /// denied.
    pub(crate) fn read() -> Option<SystemAudioPermission> {
        Self::permission(audio_capture_preflight()?)
    }

    fn permission(preflight: i32) -> Option<SystemAudioPermission> {
        match preflight {
            0 => Some(SystemAudioPermission::Granted),
            1 => Some(SystemAudioPermission::Denied),
            2 => Some(SystemAudioPermission::NotDetermined),
            _ => None,
        }
    }
}

/// What a finished recording says about the permission, from what macOS has on record and whether
/// the tap delivered any sound.
pub(crate) struct SystemAudioTapEvidence;

impl SystemAudioTapEvidence {
    /// The permission the recording proved; `None` when it proved nothing.
    ///
    /// Sound can only arrive with the permission. Without sound, the record decides: a granted or
    /// unreadable one is a silent simulator, anything else is macOS handing out zeros.
    pub(crate) fn permission(
        heard_sound: bool,
        on_record: Option<SystemAudioPermission>,
    ) -> Option<SystemAudioPermission> {
        if heard_sound { Some(SystemAudioPermission::Granted) } else { on_record }
    }

    /// Whether a block has any sample that is not zero (a negative zero is zero too).
    pub(crate) fn has_sound(samples: &[u8], format: ScreenAudioSampleFormat) -> bool {
        match format {
            ScreenAudioSampleFormat::Float32 => {
                samples.as_chunks::<4>().0.iter().any(|sample| u32::from_ne_bytes(*sample) & 0x7FFF_FFFF != 0)
            }
            ScreenAudioSampleFormat::Int16 => samples.iter().any(|byte| *byte != 0),
        }
    }

    /// Whether the track is macOS's zeros and not the simulator's silence.
    pub(crate) fn is_refusal(heard_sound: bool, on_record: Option<SystemAudioPermission>) -> bool {
        !heard_sound && on_record.is_some_and(|permission| permission != SystemAudioPermission::Granted)
    }
}

#[cfg(test)]
mod tests {
    use trail_device::SystemAudioPermission::{Denied, Granted, NotDetermined};

    use super::*;

    #[test]
    fn what_macos_has_on_record_and_nothing_for_an_unknown_value() {
        for (value, expected) in
            [(0, Some(Granted)), (1, Some(Denied)), (2, Some(NotDetermined)), (3, None), (-1, None)]
        {
            assert_eq!(SystemAudioPermissionReader::permission(value), expected, "{value}");
        }
    }

    #[test]
    fn a_recording_with_no_sound_is_a_refusal_only_without_the_granted_permission() {
        for (heard, on_record, expected) in [
            (false, Some(NotDetermined), true),
            (false, Some(Denied), true),
            (false, Some(Granted), false),
            (false, None, false),
            (true, Some(NotDetermined), false),
            (true, Some(Denied), false),
            (true, Some(Granted), false),
            (true, None, false),
        ] {
            assert_eq!(SystemAudioTapEvidence::is_refusal(heard, on_record), expected, "{heard} {on_record:?}");
        }
    }

    #[test]
    fn sound_proves_the_permission_and_silence_repeats_the_record() {
        for (heard, on_record, expected) in [
            (true, Some(NotDetermined), Some(Granted)),
            (true, None, Some(Granted)),
            (false, Some(NotDetermined), Some(NotDetermined)),
            (false, Some(Granted), Some(Granted)),
            (false, None, None),
        ] {
            assert_eq!(SystemAudioTapEvidence::permission(heard, on_record), expected, "{heard} {on_record:?}");
        }
    }

    #[test]
    fn a_block_has_sound_when_any_sample_is_not_zero() {
        let bytes = |samples: [f32; 4]| samples.iter().flat_map(|sample| sample.to_ne_bytes()).collect::<Vec<_>>();
        let float = ScreenAudioSampleFormat::Float32;
        let int = ScreenAudioSampleFormat::Int16;
        assert!(!SystemAudioTapEvidence::has_sound(&bytes([0.0, -0.0, 0.0, 0.0]), float));
        assert!(SystemAudioTapEvidence::has_sound(&bytes([0.0, 0.0, 0.000_01, 0.0]), float));
        assert!(!SystemAudioTapEvidence::has_sound(&[0; 8], int));
        assert!(SystemAudioTapEvidence::has_sound(&[0, 0, 1, 0], int));
        assert!(!SystemAudioTapEvidence::has_sound(&[], float));
    }
}
