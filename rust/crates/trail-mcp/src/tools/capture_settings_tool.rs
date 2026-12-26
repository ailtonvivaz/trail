//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, no_arguments, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::json;
use trail_client_models::TrailCaptureSettings;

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

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_capture_settings", read);
    handlers.tool("set_capture_settings", change);
}

async fn read(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    no_arguments(&arguments)?;
    told(&context.client.capture_settings().await?)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_sound: Option<bool>,
    sound_reminder_suppressed: Option<bool>,
}

async fn change(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(arguments, &["deviceSound", "soundReminderSuppressed"])?;
    if arguments.device_sound.is_none() && arguments.sound_reminder_suppressed.is_none() {
        return refuse("Pass deviceSound, soundReminderSuppressed, or both.");
    }
    told(&context.client.change_capture_settings(arguments.device_sound, arguments.sound_reminder_suppressed).await?)
}

fn told(settings: &TrailCaptureSettings) -> ToolAnswer {
    let sound =
        if settings.records_device_sound { "videos record the device's sound" } else { "videos record no sound" };
    answer(
        &format!("{sound}; System Audio Recording: {}.", settings.system_audio_permission.as_str()),
        &json!({
            "deviceSound": settings.records_device_sound,
            "soundReminderSuppressed": settings.sound_reminder_suppressed,
            "systemAudioPermission": settings.system_audio_permission,
        }),
    )
}
