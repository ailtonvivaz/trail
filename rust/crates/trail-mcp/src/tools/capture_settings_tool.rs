//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;

pub(crate) fn get_capture_settings() -> Tool {
    Tool {
        name: "get_capture_settings".into(),
        title: "Get Capture Settings".into(),
        description: "Reads what Captures do, same as `trail capture settings`: `deviceSound` (a screen video records the device's sound), `soundReminderSuppressed` and `systemAudioPermission` (macOS System Audio Recording: `granted`, `denied`, `notDetermined`).".into(),
        input_schema: schema::root_object(&[], &[]),
        annotations: support::read_only_annotations("Get Capture Settings"),
        output_schema: Some(schema::root_object(&[("deviceSound", schema::boolean()),("soundReminderSuppressed", schema::boolean()),("systemAudioPermission", schema::enumeration(&values::<TrailSystemAudioPermission>()))], &["deviceSound","soundReminderSuppressed","systemAudioPermission"])),
        meta: None,
    }
}

pub(crate) fn set_capture_settings() -> Tool {
    Tool {
        name: "set_capture_settings".into(),
        title: "Set Capture Settings".into(),
        description: "Changes what Captures do, same as `trail capture settings`. Pass `deviceSound` (true: videos record the device's sound on the iOS Simulator, the Android Emulator, Android 13+ and iPhone/iPad on iOS 27+; turning it on asks macOS for System Audio Recording) and/or `soundReminderSuppressed`. Only change these when the person asks. For one video use capture_screen `deviceSound`. Returns the settings after the change.".into(),
        input_schema: schema::root_object(&[("deviceSound", schema::described_boolean("True: a screen video records the device's sound. False: no sound.")),("soundReminderSuppressed", schema::described_boolean("True: Trail Desktop stops reminding that a video has no sound."))], &[]),
        annotations: support::mutating_annotations("Set Capture Settings", false, true),
        output_schema: Some(schema::root_object(&[("deviceSound", schema::boolean()),("soundReminderSuppressed", schema::boolean()),("systemAudioPermission", schema::enumeration(&values::<TrailSystemAudioPermission>()))], &["deviceSound","soundReminderSuppressed","systemAudioPermission"])),
        meta: None,
    }
}
