//! TalkBack: the builds Trail knows, what the guest reports, the settings Trail changes to turn it
//! on, and its keyboard shortcuts.

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::TrailResult;
use trail_runtime::{
    DeviceSessionConnection, NormalizedPoint, ScreenReaderKind, ScreenReaderState, ScreenReaderVariant,
};

use crate::device_user::AndroidDeviceUser;
use crate::shell_command::AndroidShell;

/// A TalkBack build Trail knows, by its package and accessibility service. The list is explicit
/// (no matching by name): Google's TalkBack ships in `google_apis`/Play images and on most phones;
/// Samsung's One UI ships its own build under another package.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidTalkBackVariant {
    pub id: ScreenReaderVariant,
    pub package_name: &'static str,
    /// The flattened component written to `enabled_accessibility_services`.
    pub service_component: &'static str,
}

impl AndroidTalkBackVariant {
    pub const GOOGLE: Self = Self {
        id: ScreenReaderVariant::Google,
        package_name: "com.google.android.marvin.talkback",
        service_component: "com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService",
    };
    pub const SAMSUNG: Self = Self {
        id: ScreenReaderVariant::Samsung,
        package_name: "com.samsung.android.accessibility.talkback",
        service_component: "com.samsung.android.accessibility.talkback/com.samsung.android.marvin.talkback.TalkBackService",
    };

    /// Every known build, in the order Trail picks one to turn on: the device maker's own build
    /// first, because it is what the device's users hear.
    pub const KNOWN: [Self; 2] = [Self::SAMSUNG, Self::GOOGLE];

    /// The known build whose service this component names (full or short form).
    pub fn owning(component: &str) -> Option<Self> {
        Self::KNOWN
            .into_iter()
            .find(|variant| component.strip_prefix(variant.package_name).is_some_and(|rest| rest.starts_with('/')))
    }
}

/// The lines of a shell answer, empty ones kept: each command of a script answers on its own line.
fn answer_lines(output: &str) -> Vec<&str> {
    output.split('\n').map(str::trim).collect()
}

/// TalkBack as the guest reports it, from one shell round trip.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidTalkBackObservation {
    /// The known builds the device has, in [`AndroidTalkBackVariant::KNOWN`] order. An image
    /// without any (AOSP) has none.
    pub installed_variants: Vec<AndroidTalkBackVariant>,
    /// The build whose service is in `enabled_accessibility_services` with accessibility on.
    pub enabled_variant: Option<AndroidTalkBackVariant>,
    /// TalkBack explores by touch: a finger focuses, a double tap activates.
    pub explores_touch: bool,
}

impl AndroidTalkBackObservation {
    pub fn new(
        installed_variants: Vec<AndroidTalkBackVariant>,
        enabled_variant: Option<AndroidTalkBackVariant>,
        explores_touch: bool,
    ) -> Self {
        Self { installed_variants, enabled_variant, explores_touch }
    }

    /// Settings, then one `installed:<package>` line per known package present and enabled (a
    /// disabled build cannot be turned on). A missing package is not a failure: the script always
    /// ends successfully, so "not installed" never reads as a broken transport.
    pub fn shell_script() -> String {
        let packages = AndroidTalkBackVariant::KNOWN.map(|variant| variant.package_name).join(" ");
        format!(
            "settings get secure enabled_accessibility_services; \
             settings get secure accessibility_enabled; \
             settings get secure touch_exploration_enabled; \
             for p in {packages}; do \
             pm list packages -e {} \"$p\" 2>/dev/null \
             | grep -qx \"package:$p\" && echo \"installed:$p\"; \
             done; true",
            AndroidDeviceUser::DEVICE_SCRIPT_FLAG
        )
    }

    pub fn from_shell_output(output: &str) -> Self {
        let lines = answer_lines(output);
        let line = |index: usize| lines.get(index).copied().unwrap_or("");
        let enabled_variant = (line(1) == "1")
            .then(|| {
                AndroidTalkBackSettings::services(Some(line(0)))
                    .iter()
                    .find_map(|component| AndroidTalkBackVariant::owning(component))
            })
            .flatten();
        let present: Vec<&str> = lines.iter().skip(3).filter_map(|line| line.strip_prefix("installed:")).collect();
        Self {
            installed_variants: AndroidTalkBackVariant::KNOWN
                .into_iter()
                .filter(|variant| present.contains(&variant.package_name))
                .collect(),
            enabled_variant,
            explores_touch: line(2) == "1",
        }
    }

    pub fn installed(&self) -> bool {
        !self.installed_variants.is_empty()
    }

    pub fn enabled(&self) -> bool {
        self.enabled_variant.is_some()
    }

    /// The build that is on or, while off, the one turning TalkBack on uses: what the device
    /// already has, never one Trail would have to install.
    pub fn preferred_variant(&self) -> Option<AndroidTalkBackVariant> {
        self.enabled_variant.or_else(|| self.installed_variants.first().copied())
    }

    pub fn state(&self) -> Option<ScreenReaderState> {
        if !self.installed() && !self.enabled() {
            return None;
        }
        let mut state = ScreenReaderState::new(self.enabled(), ScreenReaderKind::TalkBack);
        state.variant = self.preferred_variant().map(|variant| variant.id);
        state.installed_variants = Some(self.installed_variants.iter().map(|variant| variant.id).collect());
        Some(state)
    }
}

/// The device's speech rate: `Settings.Secure.tts_default_rate`, a percentage of the normal rate
/// (100 is normal). TalkBack passes it with every phrase it speaks, so writing it changes
/// TalkBack's rate without root. Unset reads as 100. The range is Android's own Text-to-speech
/// slider.
pub struct AndroidSpeechRateSetting;

impl AndroidSpeechRateSetting {
    pub const NORMAL: i64 = 100;
    pub const MINIMUM: i64 = 10;
    pub const MAXIMUM: i64 = 600;

    pub const READ_SCRIPT: &'static str = "settings get secure tts_default_rate";

    pub fn write_script(rate: i64) -> String {
        format!("settings put secure tts_default_rate {}", rate.clamp(Self::MINIMUM, Self::MAXIMUM))
    }

    /// `null` or an unreadable value is the normal rate; a value another tool left outside the
    /// slider reads as its nearest end, so the reported value always lies in the reported range.
    pub fn rate(shell_output: &str) -> i64 {
        match shell_output.trim().parse::<i64>() {
            Ok(value) if value > 0 => value.clamp(Self::MINIMUM, Self::MAXIMUM),
            _ => Self::NORMAL,
        }
    }
}

/// The volume TalkBack speaks at on the device's speaker: `Settings.System.volume_a11y_speaker`, an
/// index from 0 to 15. With nothing stored, Android copies the media volume when TalkBack turns on; a
/// new Emulator has that at 5 of 15, about 31 dB below the voice, and its recorded sound comes after
/// the volume (measured on API 36 and 37). Android reads the setting when TalkBack turns on, so it is
/// written before.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AndroidTalkBackSpeechVolume {
    /// What Trail writes to turn TalkBack on: the voice as loud as its engine makes it.
    Full {},
    /// What the device had before Trail; `None` = nothing stored.
    Original {
        /// The restore record is shared with other Trail builds, which name this field `_0`.
        #[serde(rename = "_0", default, skip_serializing_if = "Option::is_none")]
        value: Option<String>,
    },
}

impl AndroidTalkBackSpeechVolume {
    pub const SETTING_NAME: &'static str = "volume_a11y_speaker";
    const FULL_INDEX: &'static str = "15";

    pub fn original(value: Option<String>) -> Self {
        Self::Original { value }
    }

    /// Putting the original back leaves alone a volume the person chose while TalkBack was on.
    fn write_script(&self) -> String {
        let (name, full) = (Self::SETTING_NAME, Self::FULL_INDEX);
        match self {
            Self::Full {} => format!("settings put system {name} {full}"),
            Self::Original { value } => {
                let write = match value {
                    Some(value) => format!("settings put system {name} {}", AndroidShell::quote(value)),
                    None => format!("settings delete system {name} >/dev/null"),
                };
                format!("if [ \"$(settings get system {name})\" = {full} ]; then {write}; fi")
            }
        }
    }
}

/// The guest settings Trail changes to turn TalkBack on, captured before the change so they can be
/// restored exactly. `None` = the setting did not exist (`null`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AndroidTalkBackSettings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled_accessibility_services: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accessibility_enabled: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_speech_engine: Option<String>,
    /// `None` = Trail leaves this device's volume alone (a phone, whose volume is its person's).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speech_volume: Option<AndroidTalkBackSpeechVolume>,
}

impl AndroidTalkBackSettings {
    pub const READ_SCRIPT: &'static str = "settings get secure enabled_accessibility_services; \
         settings get secure accessibility_enabled; \
         settings get secure tts_default_synth";
    /// `READ_SCRIPT`, then the speech volume, for a device whose volume Trail manages (an Emulator).
    pub const READ_SCRIPT_WITH_SPEECH_VOLUME: &'static str = "settings get secure enabled_accessibility_services; \
         settings get secure accessibility_enabled; \
         settings get secure tts_default_synth; \
         settings get system volume_a11y_speaker";

    pub const TRAIL_SPEECH_ENGINE: &'static str = "app.vivaz.trail.runner";

    pub fn new(
        enabled_accessibility_services: Option<String>,
        accessibility_enabled: Option<String>,
        default_speech_engine: Option<String>,
    ) -> Self {
        Self { enabled_accessibility_services, accessibility_enabled, default_speech_engine, speech_volume: None }
    }

    /// The output of `READ_SCRIPT`.
    pub fn from_shell_output(output: &str) -> Self {
        Self { speech_volume: None, ..Self::from_shell_output_with_speech_volume(output) }
    }

    /// The output of `READ_SCRIPT_WITH_SPEECH_VOLUME`.
    pub fn from_shell_output_with_speech_volume(output: &str) -> Self {
        let lines = answer_lines(output);
        let value = |index: usize| {
            lines.get(index).filter(|line| !line.is_empty() && **line != "null").map(|line| (*line).to_owned())
        };
        Self {
            speech_volume: Some(AndroidTalkBackSpeechVolume::original(value(3))),
            ..Self::new(value(0), value(1), value(2))
        }
    }

    pub fn services(raw: Option<&str>) -> Vec<String> {
        match raw {
            Some(raw) if raw != "null" => {
                raw.split(':').filter(|service| !service.is_empty()).map(str::to_owned).collect()
            }
            _ => Vec::new(),
        }
    }

    /// These settings as they were before Trail's own Session touched them. The Runner's
    /// UiAutomation is an accessibility client: while it is connected the system keeps
    /// `accessibility_enabled` at 1 and puts it back to 0 when it leaves. With no accessibility
    /// service in the list, that 1 is Trail's own, so the original is 0; restoring the 1 would
    /// leave the flag on with nothing enabled once the Runner is gone.
    pub fn without_trail_client_flag(&self) -> Self {
        let mut copy = self.clone();
        if Self::services(self.enabled_accessibility_services.as_deref()).is_empty() {
            copy.accessibility_enabled = Some("0".to_owned());
        }
        copy
    }

    /// Any known TalkBack build's service: only one TalkBack runs at a time.
    pub fn is_talkback(component: &str) -> bool {
        AndroidTalkBackVariant::owning(component).is_some()
    }

    /// Whether these settings leave a TalkBack running.
    pub fn enables_talkback(&self) -> bool {
        self.accessibility_enabled.as_deref() == Some("1")
            && Self::services(self.enabled_accessibility_services.as_deref())
                .iter()
                .any(|service| Self::is_talkback(service))
    }

    fn other_services(&self) -> Vec<String> {
        let mut services = Self::services(self.enabled_accessibility_services.as_deref());
        services.retain(|service| !Self::is_talkback(service));
        services
    }

    /// These settings with `variant`'s TalkBack added to the services the user already had (none
    /// removed; another TalkBack build is replaced, two would speak over each other).
    pub fn enabling_talkback(&self, variant: AndroidTalkBackVariant) -> Self {
        let mut services = self.other_services();
        services.push(variant.service_component.to_owned());
        Self {
            enabled_accessibility_services: Some(services.join(":")),
            accessibility_enabled: Some("1".to_owned()),
            // TalkBack hands Trail's engine every phrase whole; the Runner forwards it to the
            // device's own voice so it is still heard.
            default_speech_engine: Some(Self::TRAIL_SPEECH_ENGINE.to_owned()),
            speech_volume: self.speech_volume.as_ref().map(|_| AndroidTalkBackSpeechVolume::Full {}),
        }
    }

    /// These settings with every TalkBack build taken out, for a reader Trail did not turn on.
    pub fn disabling_talkback(&self) -> Self {
        let services = self.other_services();
        let mut copy = self.clone();
        if services.is_empty() {
            copy.enabled_accessibility_services = None;
            copy.accessibility_enabled = Some("0".to_owned());
        } else {
            copy.enabled_accessibility_services = Some(services.join(":"));
        }
        copy.speech_volume = None;
        copy
    }

    /// One shell script that writes every setting (`delete` for a `None` one). The full volume goes
    /// before TalkBack turns on, which is when Android reads it; the original goes back after TalkBack
    /// is off.
    pub fn write_script(&self) -> String {
        fn write(key: &str, value: Option<&str>) -> String {
            match value {
                Some(value) => format!("settings put secure {key} {}", AndroidShell::quote(value)),
                None => format!("settings delete secure {key} >/dev/null"),
            }
        }
        let mut scripts = vec![
            write("enabled_accessibility_services", self.enabled_accessibility_services.as_deref()),
            write("accessibility_enabled", self.accessibility_enabled.as_deref()),
            write("tts_default_synth", self.default_speech_engine.as_deref()),
        ];
        match &self.speech_volume {
            Some(volume @ AndroidTalkBackSpeechVolume::Full {}) => scripts.insert(0, volume.write_script()),
            Some(volume @ AndroidTalkBackSpeechVolume::Original { .. }) => scripts.push(volume.write_script()),
            None => {}
        }
        scripts.join("; ")
    }
}

/// TalkBack keyboard shortcuts with the default keymap, sent through the AVD's hardware keyboard.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidTalkBackShortcut {
    pub modifiers: &'static [&'static str],
    pub key: &'static str,
}

impl AndroidTalkBackShortcut {
    const fn chord(modifiers: &'static [&'static str], key: &'static str) -> Self {
        Self { modifiers, key }
    }

    pub const NEXT: Self = Self::chord(&["Alt"], "ArrowRight");
    pub const PREVIOUS: Self = Self::chord(&["Alt"], "ArrowLeft");
    pub const FIRST: Self = Self::chord(&["Alt", "Control"], "ArrowLeft");
    pub const LAST: Self = Self::chord(&["Alt", "Control"], "ArrowRight");
    pub const ACTIVATE: Self = Self::chord(&["Alt"], "Enter");
    pub const LONG_PRESS: Self = Self::chord(&["Alt", "Shift"], "Enter");
    pub const READING_CONTROL_NEXT: Self = Self::chord(&["Alt", "Shift", "Control"], "ArrowDown");
    pub const READING_CONTROL_PREVIOUS: Self = Self::chord(&["Alt", "Shift", "Control"], "ArrowUp");
    pub const READING_CONTROL_ITEM_NEXT: Self = Self::chord(&["Alt"], "ArrowDown");
    pub const READING_CONTROL_ITEM_PREVIOUS: Self = Self::chord(&["Alt"], "ArrowUp");
    pub const BACK: Self = Self::chord(&["Alt"], "Backspace");
    pub const MAGIC_TAP: Self = Self::chord(&["Alt", "Shift"], " ");

    // Enhanced keymap (TalkBack 16.2+): the TalkBack key is Search (Meta).
    pub const ENHANCED_NEXT: Self = Self::chord(&["Meta"], "ArrowRight");
    pub const ENHANCED_PREVIOUS: Self = Self::chord(&["Meta"], "ArrowLeft");
    pub const ENHANCED_FIRST: Self = Self::chord(&["Meta", "Control"], "ArrowLeft");
    pub const ENHANCED_LAST: Self = Self::chord(&["Meta", "Control"], "ArrowRight");
    pub const ENHANCED_ACTIVATE: Self = Self::chord(&["Meta"], " ");
    pub const ENHANCED_LONG_PRESS: Self = Self::chord(&["Meta", "Shift"], " ");
    pub const ENHANCED_READING_CONTROL_NEXT: Self = Self::chord(&["Meta", "Shift"], "ArrowRight");
    pub const ENHANCED_READING_CONTROL_PREVIOUS: Self = Self::chord(&["Meta", "Shift"], "ArrowLeft");
    /// TalkBack 17.1 says it itself: "Action + Up or Down arrow to read by words" (the help page's
    /// tables disagree with each other).
    pub const ENHANCED_READING_CONTROL_ITEM_NEXT: Self = Self::chord(&["Meta"], "ArrowDown");
    pub const ENHANCED_READING_CONTROL_ITEM_PREVIOUS: Self = Self::chord(&["Meta"], "ArrowUp");
    pub const ENHANCED_MAGIC_TAP: Self = Self::chord(&["Meta", "Control"], "Enter");
}

/// TalkBack's keyboard keymap. The Default keymap uses Alt as the TalkBack key; the Enhanced
/// keymap (TalkBack 16.2 and later turn it on at first activation) uses the keyboard's Action key,
/// Search (Meta) on Android, with other chords for clicks, reading controls and media, and none
/// for Back (support.google.com/accessibility/android/answer/6110948). The keymap is a TalkBack
/// setting Trail cannot read, so it follows the installed version, never a second try (a second
/// chord would act twice).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidTalkBackKeymap {
    Standard,
    Enhanced,
}

impl AndroidTalkBackKeymap {
    /// `version_name` as `dumpsys package` prints it (`17.1.0.1003738110`); unknown = Default.
    pub fn new(version_name: Option<&str>) -> Self {
        let mut parts = version_name.unwrap_or("").split('.').filter(|part| !part.is_empty()).map(|part| {
            let end = part.find(|c: char| !c.is_ascii_digit()).unwrap_or(part.len());
            part[..end].parse::<i64>().ok()
        });
        match (parts.next().flatten(), parts.next().flatten()) {
            (Some(major), Some(minor)) if (major, minor) >= (16, 2) => Self::Enhanced,
            _ => Self::Standard,
        }
    }

    /// One shell command printing the `versionName=` line of `package_name`, nothing when absent.
    pub fn version_script(package_name: &str) -> String {
        format!("dumpsys package {} 2>/dev/null | grep -m1 'versionName='; true", AndroidShell::quote(package_name))
    }

    /// The version in `version_script`'s output.
    pub fn version_name(shell_output: &str) -> Option<String> {
        shell_output
            .split('\n')
            .find_map(|line| line.trim().strip_prefix("versionName="))
            .filter(|version| !version.is_empty())
            .map(str::to_owned)
    }
}

/// How a cursor move reached TalkBack.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidTalkBackCursorMove {
    /// A finger TalkBack's touch exploration interpreted.
    Finger,
    /// Accessibility focus set by the Runner; `focused` is false when nothing TalkBack focuses is
    /// there.
    AccessibilityFocus { focused: bool },
}

/// The Session's TalkBack surface for the screen reader tool: settings over ADB, shortcuts and
/// gestures through the device's own input, which TalkBack's filter sees.
#[async_trait]
pub trait AndroidScreenReaderConnection: DeviceSessionConnection {
    /// A fresh read (the cache is dropped first).
    async fn talkback_observation_now(&self) -> TrailResult<AndroidTalkBackObservation>;
    /// On as read moments ago, so quick commands do not each wait for a read; off is always read
    /// again.
    async fn talkback_observation_for_command(&self) -> TrailResult<AndroidTalkBackObservation> {
        self.talkback_observation_now().await
    }
    async fn talkback_settings(&self) -> TrailResult<AndroidTalkBackSettings>;
    /// Grants `variant` its notification permission before it starts: granting it while TalkBack
    /// runs turns TalkBack off.
    async fn prepare_talkback(&self, variant: AndroidTalkBackVariant) -> TrailResult<()>;
    async fn apply_talkback_settings(&self, settings: &AndroidTalkBackSettings) -> TrailResult<()>;
    /// The installed `versionName` of `variant`, `None` when it is not known.
    async fn talkback_version_name(&self, variant: AndroidTalkBackVariant) -> TrailResult<Option<String>>;
    async fn send_talkback_shortcut(&self, shortcut: AndroidTalkBackShortcut) -> TrailResult<()>;
    /// `tts_default_rate` (percent; 100 normal).
    async fn speech_rate_setting(&self) -> TrailResult<i64>;
    async fn set_speech_rate_setting(&self, rate: i64) -> TrailResult<()>;
    /// Puts TalkBack's cursor on what is under `point`, the way this device can: a finger where
    /// touch exploration sees it (the Emulator's own input), accessibility focus from the Runner
    /// where an injected finger would skip TalkBack and activate the element (a phone).
    async fn talkback_move_cursor(&self, point: NormalizedPoint) -> TrailResult<AndroidTalkBackCursorMove>;
    async fn talkback_two_finger_swipe(&self, from: NormalizedPoint, to: NormalizedPoint) -> TrailResult<()>;
    /// The system's Back key, for the reader's escape where its keymap has no chord for it (the
    /// Enhanced keymap); Back is the system's, TalkBack does not need to see it.
    async fn send_system_back(&self) -> TrailResult<()>;
}
