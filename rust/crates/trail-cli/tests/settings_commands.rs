//! `trail quit-settings`, `trail capture settings` and `trail diagnostics export`.

use crate::support;

use std::path::Path;

use async_trait::async_trait;
use support::{Harness, host_path, run};
use trail_api as api;
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    TrailCaptureSettings, TrailQuitDevicesPolicy, TrailQuitSettings, TrailSystemAudioPermission,
};
use trail_support_export::{DiagnosticsExport, DiagnosticsSection, DiagnosticsSectionStatus};

struct Fake {
    harness: Harness,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn quit_settings(&self) -> TrailClientResult<TrailQuitSettings> {
        Ok(TrailQuitSettings::default())
    }

    async fn change_quit_settings(
        &self,
        keep_in_menu_bar: Option<bool>,
        devices_on_quit: Option<api::QuitDevicesPolicy>,
    ) -> TrailClientResult<TrailQuitSettings> {
        self.harness.record(format!("{keep_in_menu_bar:?} {devices_on_quit:?}"));
        Ok(TrailQuitSettings {
            keep_in_menu_bar: keep_in_menu_bar.unwrap_or(true),
            devices_on_quit: match devices_on_quit {
                Some(api::QuitDevicesPolicy::ShutDown) => TrailQuitDevicesPolicy::ShutDown,
                Some(api::QuitDevicesPolicy::KeepRunning) => TrailQuitDevicesPolicy::KeepRunning,
                Some(api::QuitDevicesPolicy::Ask) | None => TrailQuitDevicesPolicy::Ask,
            },
        })
    }

    async fn capture_settings(&self) -> TrailClientResult<TrailCaptureSettings> {
        Ok(TrailCaptureSettings {
            records_device_sound: false,
            sound_reminder_suppressed: false,
            system_audio_permission: TrailSystemAudioPermission::NotDetermined,
        })
    }

    async fn change_capture_settings(
        &self,
        records_device_sound: Option<bool>,
        sound_reminder_suppressed: Option<bool>,
    ) -> TrailClientResult<TrailCaptureSettings> {
        self.harness.record(format!("{records_device_sound:?} {sound_reminder_suppressed:?}"));
        Ok(TrailCaptureSettings {
            records_device_sound: records_device_sound.unwrap_or(false),
            sound_reminder_suppressed: sound_reminder_suppressed.unwrap_or(false),
            system_audio_permission: TrailSystemAudioPermission::Granted,
        })
    }

    async fn export_diagnostics(
        &self,
        destination: Option<&Path>,
        _note: Option<&str>,
    ) -> TrailClientResult<DiagnosticsExport> {
        let destination = destination.map(Path::to_path_buf).unwrap_or_default();
        self.harness.record(destination.display().to_string());
        Ok(DiagnosticsExport {
            path: destination.join("trail-diagnostics.zip").display().to_string(),
            size_bytes: 2_048,
            sections: vec![
                DiagnosticsSection {
                    name: "logs".to_owned(),
                    status: DiagnosticsSectionStatus::Collected,
                    detail: Some("3 files".to_owned()),
                },
                DiagnosticsSection {
                    name: "doctor".to_owned(),
                    status: DiagnosticsSectionStatus::Skipped,
                    detail: Some("The daemon is not running.".to_owned()),
                },
            ],
        })
    }
}

#[tokio::test]
async fn quit_settings_reads_and_changes_only_what_is_named() {
    let fake = Fake { harness: Harness::new() };
    assert_eq!(run(&fake, &["quit-settings"]).await, 0);
    assert!(fake.harness.output().contains("Keep in menu bar: on"));
    assert!(fake.harness.calls().is_empty());

    assert_eq!(run(&fake, &["quit-settings", "--keep-in-menu-bar", "off", "--devices-on-quit", "shutDown"]).await, 0);
    assert_eq!(fake.harness.calls(), ["Some(false) Some(ShutDown)"]);
    let output = fake.harness.output();
    assert!(output.contains("Keep in menu bar: off"));
    assert!(output.contains("Devices on quit: shutDown"));
}

#[tokio::test]
async fn capture_settings_reads_and_changes_only_what_is_named() {
    let fake = Fake { harness: Harness::new() };
    assert_eq!(run(&fake, &["capture", "settings"]).await, 0);
    assert!(fake.harness.output().contains("Device sound: off"));
    assert!(fake.harness.calls().is_empty());

    assert_eq!(run(&fake, &["capture", "settings", "--device-sound", "on"]).await, 0);
    assert_eq!(fake.harness.calls(), ["Some(true) None"]);
    assert!(fake.harness.output().contains("Device sound: on"));
}

#[tokio::test]
async fn diagnostics_export_writes_into_the_current_folder_or_where_output_says() {
    let fake = Fake { harness: Harness::new() };
    assert_eq!(run(&fake, &["diagnostics", "export"]).await, 0);
    assert_eq!(run(&fake, &["diagnostics", "export", "--output", "support"]).await, 0);

    assert_eq!(fake.harness.calls(), ["/Users/dev/work".to_owned(), host_path("/Users/dev/work/support")]);
    let output = fake.harness.output();
    let archive = Path::new("/Users/dev/work").join("trail-diagnostics.zip");
    assert!(output.contains(&archive.display().to_string()));
    assert!(output.contains("  logs: collected (3 files)"));
    assert!(output.contains("  doctor: skipped (The daemon is not running.)"));
}
