//! The hardware profiles Trail can create an AVD for.

/// A hardware profile Trail can create an AVD for and frame: the Pixels that have an official AOSP
/// device-art skin (`device-art-resources/<id>`, see `AndroidSkinFetcher`) and a mirror frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AndroidDeviceModel {
    pub id: &'static str,
    pub name: &'static str,
    pub screen_width: u32,
    pub screen_height: u32,
    pub density: u32,
}

/// Screen dimensions, density and hinge settings come from Android Studio's hardware profiles
/// (the `<d:device>` entries of `tools.sdklib.jar`) and the Pixel tech specs.
pub struct AndroidDeviceModels;

const PIXEL_9_PRO_FOLD: &str = "pixel_9_pro_fold";

const fn model(id: &'static str, name: &'static str, width: u32, height: u32, density: u32) -> AndroidDeviceModel {
    AndroidDeviceModel { id, name, screen_width: width, screen_height: height, density }
}

impl AndroidDeviceModels {
    /// Newest first. The Pixel 9 is the default.
    pub const ALL: [AndroidDeviceModel; 5] = [
        model("pixel_9", "Pixel 9", 1080, 2424, 420),
        model("pixel_9_pro", "Pixel 9 Pro", 1280, 2856, 495),
        model(PIXEL_9_PRO_FOLD, "Pixel 9 Pro Fold", 2076, 2152, 390),
        model("pixel_8", "Pixel 8", 1080, 2400, 420),
        model("pixel_tablet", "Pixel Tablet", 2560, 1600, 276),
    ];

    pub fn model(id: &str) -> Option<AndroidDeviceModel> {
        Self::ALL.into_iter().find(|model| model.id == id)
    }

    /// The main LCD is the inner panel. The emulator needs the cover region and hinge sensor
    /// together to expose the second built-in display to Android, even without a device skin.
    pub(crate) fn fold_settings(id: &str) -> &'static [&'static str] {
        match id {
            PIXEL_9_PRO_FOLD => &[
                "hw.displayRegion.0.1.xOffset=0",
                "hw.displayRegion.0.1.yOffset=0",
                "hw.displayRegion.0.1.width=1080",
                "hw.displayRegion.0.1.height=2424",
                "hw.sensor.hinge=yes",
                "hw.sensor.hinge.count=1",
                "hw.sensor.hinge.type=1",
                "hw.sensor.hinge.sub_type=1",
                "hw.sensor.hinge.ranges=0-180",
                "hw.sensor.hinge.defaults=180",
                "hw.sensor.hinge.areas=1038-0-0-2152",
                "hw.sensor.posture_list=1, 2, 3",
                "hw.sensor.hinge_angles_posture_definitions=0-30, 30-150, 150-180",
                "hw.sensor.hinge.fold_to_displayRegion.0.1_at_posture=1",
            ],
            _ => &[],
        }
    }

    /// An AVD id from a name people typed: anything outside `A-Z a-z 0-9 . _ -` becomes `_`.
    pub fn avd_identifier(display_name: &str) -> String {
        let mapped: String = display_name
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || "._-".contains(c) { c } else { '_' })
            .collect();
        let text = mapped.trim_matches('_');
        if text.is_empty() { "Trail_Device".to_owned() } else { text.to_owned() }
    }
}
