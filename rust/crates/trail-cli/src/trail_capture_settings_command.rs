use async_trait::async_trait;
use trail_args::{Arg, arg_enum, arguments};
use trail_client_models::TrailCaptureSettings;

use crate::environment::CommandEnvironment;
use crate::*;

arg_enum! {
    pub enum CaptureSwitch {
        On = "on",
        Off = "off",
    }
}

arguments! {
    /// `trail capture settings`: reads, or with options changes, what Captures do. The same document as
    /// Trail Desktop's Settings and the MCP's `get_capture_settings`/`set_capture_settings`.
    pub struct CaptureSettingsCommand {
        device_sound: Option<CaptureSwitch> = Arg::option().help("on|off: a screen video records the device's sound."),
        sound_reminder_suppressed: Option<CaptureSwitch> = Arg::option().help("on|off: Trail Desktop stops reminding that a video has no sound."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureSettingsCommand {
    pub fn command() -> Command {
        Command::new("settings")
            .about("Read or change what Captures do.")
            .discussion("With no option, prints the settings. --device-sound on makes a screen video record the device's sound next to the picture: on the iOS Simulator (turning it on asks macOS for System Audio Recording), the Android Emulator, Android 13+ devices and iPhone/iPad on iOS 27+. off records no sound. One video can differ: trail capture video start --device-sound on|off. --sound-reminder-suppressed on stops Trail Desktop's reminder that a video has no sound. Trail Desktop shows every change at once.")
            .parses::<Self>()
    }
}

fn capture_settings_lines(settings: &TrailCaptureSettings) -> [String; 3] {
    let switch = |on: bool| if on { "on" } else { "off" };
    [
        format!("Device sound: {}", switch(settings.records_device_sound)),
        format!("Sound reminder suppressed: {}", switch(settings.sound_reminder_suppressed)),
        format!("System Audio Recording: {}", settings.system_audio_permission.as_str()),
    ]
}

#[async_trait]
impl TrailRun for CaptureSettingsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let device_sound = self.device_sound.map(|value| value == CaptureSwitch::On);
        let reminder = self.sound_reminder_suppressed.map(|value| value == CaptureSwitch::On);
        let changes = device_sound.is_some() || reminder.is_some();
        let command = if changes { "capture.settings.change" } else { "capture.settings" };
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let settings = if changes {
                environment.change_capture_settings(device_sound, reminder).await?
            } else {
                environment.capture_settings().await?
            };
            output.success(command, &settings, self.json, &capture_settings_lines(&settings).join("\n"))
        }
        .await;
        output.finish(command, self.json, outcome)
    }
}
