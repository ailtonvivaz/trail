//! The observations that read their state on a timer because the platform sends no event for it:
//! each is named here, with its reason, and reported by the Doctor.

use std::time::Duration;

use trail_base::DevicePlatform;
use trail_device::ObservationPollException;

/// The read interval of an Android MMKV store's content: MMKV writes through a memory map, which
/// inotify does not report.
const ANDROID_APP_DATA_MMKV_READ_INTERVAL: Duration = Duration::from_secs(3);

/// One last-resort poll.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ObservationPollExceptionEntry {
    pub code: &'static str,
    pub topics: &'static [&'static str],
    pub platforms: &'static [DevicePlatform],
    pub interval: Duration,
    pub reason: &'static str,
}

impl ObservationPollExceptionEntry {
    pub fn report(&self) -> ObservationPollException {
        ObservationPollException {
            code: self.code.to_owned(),
            topics: self.topics.iter().map(|topic| (*topic).to_owned()).collect(),
            platforms: self.platforms.to_vec(),
            interval_milliseconds: i64::try_from(self.interval.as_millis()).unwrap_or(i64::MAX),
            reason: self.reason.to_owned(),
        }
    }
}

pub struct ObservationPollExceptions;

impl ObservationPollExceptions {
    pub const METRO_START: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "metro_start",
        topics: &["reactNative"],
        platforms: &[DevicePlatform::Ios, DevicePlatform::Android],
        interval: Duration::from_secs(5),
        reason: "Metro starting has no event; stopping does.",
    };
    #[cfg(target_os = "macos")]
    pub const HOST_CAMERAS: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "mac_camera_grant",
        topics: &["hostCameras"],
        platforms: &[DevicePlatform::Ios, DevicePlatform::Android],
        interval: Duration::from_secs(60),
        reason: "macOS posts no event when the camera grant changes in System Settings.",
    };
    #[cfg(not(target_os = "macos"))]
    pub const HOST_CAMERAS: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "host_cameras",
        topics: &["hostCameras"],
        platforms: &[DevicePlatform::Android],
        interval: Duration::from_secs(60),
        reason: "Trail gets no event on this computer when a camera is plugged in or out.",
    };
    pub const ANDROID_LOCKED_RUNNER: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "android_locked_runner",
        topics: &["deviceLock", "protectedScreen", "biometricPrompt", "rotationLock"],
        platforms: &[DevicePlatform::Android],
        interval: Duration::from_secs(1),
        reason: "The lock screen stops the Runner, the source of the screen signal.",
    };
    pub const ANDROID_MMKV: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "android_mmkv_mmap",
        topics: &["appDataContent"],
        platforms: &[DevicePlatform::Android],
        interval: ANDROID_APP_DATA_MMKV_READ_INTERVAL,
        reason: "MMKV writes through a memory map, which inotify does not report.",
    };
    pub const IOS_DEVICE_ORIENTATION: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "ios_device_orientation",
        topics: &["screenGeometry"],
        platforms: &[DevicePlatform::Ios],
        interval: Duration::from_millis(500),
        reason: "A physical iPhone reports no turn by hand; only a read answers how it is held.",
    };
    pub const IOS_DEVICE_SETTINGS: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "ios_device_settings",
        topics: &["accessibilitySettings"],
        platforms: &[DevicePlatform::Ios],
        interval: Duration::from_secs(10),
        reason: "Settings changed by hand on a physical iPhone have no reliable push.",
    };
    pub const IOS_DEVICE_SCREEN_TREE: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "ios_device_screen_tree",
        topics: &["perception"],
        platforms: &[DevicePlatform::Ios],
        interval: Duration::from_secs(1),
        reason: "A physical iPhone's accessibility service does not push screen changes.",
    };
    #[cfg(target_os = "macos")]
    pub const IOS_SIMULATOR_SOUND_LEVEL: ObservationPollExceptionEntry = ObservationPollExceptionEntry {
        code: "ios_simulator_sound_level",
        topics: &["soundOutput"],
        platforms: &[DevicePlatform::Ios],
        interval: Duration::from_millis(100),
        reason: "Core Audio posts no event when what a process plays becomes audible.",
    };

    /// The ones this computer has: simulators run only on a Mac.
    pub const ALL: &[ObservationPollExceptionEntry] = &[
        Self::METRO_START,
        Self::HOST_CAMERAS,
        Self::ANDROID_LOCKED_RUNNER,
        Self::ANDROID_MMKV,
        Self::IOS_DEVICE_ORIENTATION,
        Self::IOS_DEVICE_SETTINGS,
        Self::IOS_DEVICE_SCREEN_TREE,
        #[cfg(target_os = "macos")]
        Self::IOS_SIMULATOR_SOUND_LEVEL,
    ];
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_exception_reports_its_interval_in_milliseconds() {
        let reports: Vec<(String, i64)> = ObservationPollExceptions::ALL
            .iter()
            .map(|entry| (entry.report().code, entry.report().interval_milliseconds))
            .collect();
        assert_eq!(
            reports,
            vec![
                ("metro_start".to_owned(), 5_000),
                #[cfg(target_os = "macos")]
                ("mac_camera_grant".to_owned(), 60_000),
                #[cfg(not(target_os = "macos"))]
                ("host_cameras".to_owned(), 60_000),
                ("android_locked_runner".to_owned(), 1_000),
                ("android_mmkv_mmap".to_owned(), 3_000),
                ("ios_device_orientation".to_owned(), 500),
                ("ios_device_settings".to_owned(), 10_000),
                ("ios_device_screen_tree".to_owned(), 1_000),
                #[cfg(target_os = "macos")]
                ("ios_simulator_sound_level".to_owned(), 100),
            ]
        );
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn a_computer_that_is_not_a_mac_names_nothing_of_a_mac() {
        for entry in ObservationPollExceptions::ALL {
            let said = format!("{} {}", entry.code, entry.reason);
            assert!(!["mac", "Core Audio", "simulator"].iter().any(|word| said.contains(word)), "{said}");
        }
    }

    #[test]
    fn the_locked_runner_exception_names_the_rotation_lock() {
        assert!(ObservationPollExceptions::ANDROID_LOCKED_RUNNER.topics.contains(&"rotationLock"));
    }

    #[test]
    fn the_settings_exception_names_only_the_settings_topic_every_ten_seconds_on_ios() {
        let entry = ObservationPollExceptions::IOS_DEVICE_SETTINGS;
        assert_eq!(entry.code, "ios_device_settings");
        assert_eq!(entry.topics, &["accessibilitySettings"]);
        assert_eq!(entry.platforms, &[DevicePlatform::Ios]);
        assert_eq!(entry.interval, Duration::from_secs(10));
        assert_eq!(entry.report().interval_milliseconds, 10_000);
        let codes: Vec<&str> = ObservationPollExceptions::ALL.iter().map(|entry| entry.code).collect();
        assert!(codes.contains(&"ios_device_settings"));
        assert!(!codes.contains(&"ios_device_process_discovery"));
    }

    #[test]
    fn the_doctor_names_the_metro_and_locked_runner_polls_with_their_topics_and_platforms() {
        let metro = ObservationPollExceptions::ALL[0].report();
        assert_eq!(metro.code, "metro_start");
        assert_eq!(metro.topics, ["reactNative"]);
        assert_eq!(metro.platforms, [DevicePlatform::Ios, DevicePlatform::Android]);
        assert_eq!(metro.interval_milliseconds, 5_000);
        let locked = ObservationPollExceptions::ANDROID_LOCKED_RUNNER.report();
        assert_eq!(locked.interval_milliseconds, 1_000);
        assert_eq!(locked.platforms, [DevicePlatform::Android]);
    }
}
