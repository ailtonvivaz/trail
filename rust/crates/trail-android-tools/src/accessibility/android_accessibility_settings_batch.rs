//! One shell round trip per read or change, fenced to the boot the Session was opened on.

use std::collections::{HashMap, HashSet};

use trail_android::AndroidShell;
use trail_tools::AccessibilitySettingKey as Key;

pub(super) const SECTION_MARKER_PREFIX: &str = "__TRAIL_AX_SETTINGS_V1__:";

pub(super) mod section {
    pub const BOOT_BEFORE: &str = "boot.before";
    pub const BOOT_AFTER: &str = "boot.after";
    pub const MUTATION_BEGIN: &str = "mutation.begin";
    pub const MUTATION_STATUS: &str = "mutation.status";
    pub const APPEARANCE: &str = "appearance";
    pub const TEXT_SIZE: &str = "text-size";
    pub const BOLD_TEXT: &str = "bold-text";
    pub const SDK_LEVEL: &str = "sdk-level";
    pub const INCREASE_CONTRAST: &str = "increase-contrast";
    pub const WINDOW_ANIMATION: &str = "window-animation-scale";
    pub const TRANSITION_ANIMATION: &str = "transition-animation-scale";
    pub const ANIMATOR_DURATION: &str = "animator-duration-scale";
    pub const DALTONIZER_ENABLED: &str = "daltonizer-enabled";
    pub const DALTONIZER: &str = "daltonizer";
    pub const DISPLAY_DENSITY: &str = "display-density";
    pub const DISPLAY_SIZE: &str = "display-physical-size";
    pub const INVERT_COLORS: &str = "invert-colors";
    pub const END: &str = "end";
}

/// The section a command's output lands in.
pub(super) type ReadProbe = (&'static str, &'static str);

pub(super) fn read_probes(key: Key) -> &'static [ReadProbe] {
    match key {
        Key::Appearance => &[(section::APPEARANCE, "cmd uimode night")],
        Key::TextSize => &[(section::TEXT_SIZE, "settings get system font_scale")],
        Key::DisplaySize => &[(section::DISPLAY_DENSITY, "wm density"), (section::DISPLAY_SIZE, "wm size")],
        Key::InvertColors => &[(section::INVERT_COLORS, "settings get secure accessibility_display_inversion_enabled")],
        Key::BoldText => &[
            (section::BOLD_TEXT, "settings get secure font_weight_adjustment"),
            // An unset font_weight_adjustment means "off" where the setting exists (Android 12, API
            // 31+), and "no such setting" before it.
            (section::SDK_LEVEL, "getprop ro.build.version.sdk"),
        ],
        Key::IncreaseContrast => &[(section::INCREASE_CONTRAST, "settings get secure high_text_contrast_enabled")],
        Key::ReduceMotion => &[
            (section::WINDOW_ANIMATION, "settings get global window_animation_scale"),
            (section::TRANSITION_ANIMATION, "settings get global transition_animation_scale"),
            (section::ANIMATOR_DURATION, "settings get global animator_duration_scale"),
        ],
        Key::ColorFilter => &[
            (section::DALTONIZER_ENABLED, "settings get secure accessibility_display_daltonizer_enabled"),
            (section::DALTONIZER, "settings get secure accessibility_display_daltonizer"),
        ],
        // Android has neither.
        Key::ReduceTransparency | Key::ButtonShapes => &[],
    }
}

fn marker(section: &str) -> String {
    format!("printf '%s\\n' {}", AndroidShell::quote(&format!("{SECTION_MARKER_PREFIX}{section}")))
}

fn boot_fence(expected_boot_identity: &str) -> [String; 5] {
    [
        "set -e".to_owned(),
        marker(section::BOOT_BEFORE),
        "trail_boot_before=$(cat /proc/sys/kernel/random/boot_id)".to_owned(),
        "printf '%s\\n' \"$trail_boot_before\"".to_owned(),
        format!("if [ \"$trail_boot_before\" != {} ]; then exit 91; fi", AndroidShell::quote(expected_boot_identity)),
    ]
}

pub(super) fn read_script(probes: impl Iterator<Item = ReadProbe>, expected_boot_identity: &str) -> String {
    let mut lines = boot_fence(expected_boot_identity).to_vec();
    for (section, command) in probes {
        lines.push(marker(section));
        lines.push(command.to_owned());
    }
    lines.push(marker(section::BOOT_AFTER));
    lines.push("cat /proc/sys/kernel/random/boot_id".to_owned());
    lines.push(marker(section::END));
    lines.join("; ")
}

pub(super) fn mutation_script(command: &str, expected_boot_identity: &str) -> String {
    let mut lines = boot_fence(expected_boot_identity).to_vec();
    lines.extend([
        "set +e".to_owned(),
        marker(section::MUTATION_BEGIN),
        format!("sh -c {}", AndroidShell::quote(command)),
        "trail_mutation_status=$?".to_owned(),
        marker(section::MUTATION_STATUS),
        "printf '%s\\n' \"$trail_mutation_status\"".to_owned(),
        marker(section::BOOT_AFTER),
        "cat /proc/sys/kernel/random/boot_id".to_owned(),
        "trail_boot_after_status=$?".to_owned(),
        marker(section::END),
        "if [ \"$trail_mutation_status\" -ne 0 ] || [ \"$trail_boot_after_status\" -ne 0 ]; then exit 92; fi"
            .to_owned(),
    ]);
    lines.join("; ")
}

/// A batch's output, by section.
#[derive(Debug, Default)]
pub(super) struct ParsedBatch {
    sections: HashMap<String, String>,
    seen: HashSet<String>,
    pub saw_end: bool,
}

impl ParsedBatch {
    pub fn parse(output: &str) -> Self {
        let mut batch = Self::default();
        let mut current: Option<(String, Vec<&str>)> = None;
        for line in output.split('\n') {
            if let Some(section) = line.strip_prefix(SECTION_MARKER_PREFIX) {
                batch.flush(current.take());
                batch.seen.insert(section.to_owned());
                if section == section::END {
                    batch.saw_end = true;
                } else {
                    current = Some((section.to_owned(), Vec::new()));
                }
            } else if let Some((_, lines)) = &mut current {
                lines.push(line);
            }
        }
        batch.flush(current);
        batch
    }

    fn flush(&mut self, section: Option<(String, Vec<&str>)>) {
        if let Some((name, lines)) = section {
            self.sections.insert(name, lines.join("\n").trim().to_owned());
        }
    }

    pub fn section(&self, name: &str) -> Option<&str> {
        self.sections.get(name).map(String::as_str)
    }

    pub fn has_seen(&self, name: &str) -> bool {
        self.seen.contains(name)
    }

    /// A boot id section in lowercase; `None` when it is absent or empty.
    pub fn boot_identity(&self, name: &str) -> Option<String> {
        self.section(name).filter(|value| !value.is_empty()).map(str::to_lowercase)
    }
}
