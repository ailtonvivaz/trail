//! Starting the Emulator process, and the quickboot snapshot Trail keeps per AVD.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::mdns_overrides;
use trail_android::emulator::avd::avd_folder;
use trail_android::emulator::endpoint::{end_process, endpoint_for_avd, process_is_alive};
use trail_android::log::DEVICE as LOG;
use trail_android::process_exit_waiter::wait_for_exit;
use trail_base::{ContinuousRuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_stream::SpawnLedger;

use crate::android_emulator_camera_scene::{
    AndroidAVDHome, AndroidEmulatorCameraScene, AndroidEmulatorEnvironmentFile,
};
use crate::android_emulator_host_sound::AndroidEmulatorHostSound;
use crate::android_emulator_session_emulator_connection::emulator_discovery_directory;

/// How an Emulator boot starts: from the AVD's saved quickboot snapshot, or from a power-on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorBootMode {
    Cold,
    Snapshot,
}

#[async_trait]
pub trait AndroidEmulatorLaunching: Send + Sync {
    /// Starts the Emulator process for `avd_name` and returns how it was asked to boot: `Snapshot`
    /// when the AVD has a quickboot snapshot and `cold_boot` is false, `Cold` otherwise.
    async fn launch(
        &self,
        executable_path: &Path,
        avd_name: &str,
        cold_boot: bool,
    ) -> TrailResult<AndroidEmulatorBootMode>;

    /// Whether the boot the Emulator started for `avd_name` restored the quickboot snapshot.
    /// `Some(false)` when the Emulator refused it and powered on instead (the guest is a cold boot
    /// then); `None` when the launcher cannot tell.
    async fn restored_snapshot(&self, avd_name: &str) -> Option<bool> {
        let _ = avd_name;
        None
    }

    /// The host process this launcher started for `avd_name` and that still runs, when it knows
    /// one (an Emulator started outside Trail is unknown). Lets a stop wait for the process exit.
    async fn process_identifier(&self, avd_name: &str) -> Option<u32> {
        let _ = avd_name;
        None
    }

    /// Whether the last Emulator this launcher started for `avd_name` closed on its own, with no other
    /// Emulator running that AVD now. Lets a start end at once instead of waiting for a guest that
    /// will not come.
    async fn closed_early(&self, avd_name: &str) -> bool {
        let _ = avd_name;
        false
    }

    /// Ends the Emulator process running `avd_name` by force, whoever started it, when it is still
    /// there after `grace`. `false` when no process had to be ended.
    async fn end_process(&self, avd_name: &str, grace: Duration) -> bool {
        let _ = (avd_name, grace);
        false
    }
}

/// How long a process ended by force may take to go.
const FORCED_EXIT_LIMIT: Duration = Duration::from_secs(10);

/// Starts the Emulator as a child of this process in a process group of its own, so it keeps
/// running when the daemon stops or its terminal goes away: the next daemon finds it again through
/// adb and the Emulator's discovery file.
pub struct LocalAndroidEmulatorLauncher {
    process_identifiers: Arc<Mutex<HashMap<String, u32>>>,
    /// The AVDs whose last Emulator is gone, until the next launch.
    exited: Arc<Mutex<HashSet<String>>>,
    avd_home: PathBuf,
    sound_owner: Option<String>,
}

impl Default for LocalAndroidEmulatorLauncher {
    fn default() -> Self {
        Self::new(AndroidAVDHome::directory())
    }
}

impl LocalAndroidEmulatorLauncher {
    pub fn new(avd_home: impl Into<PathBuf>) -> Self {
        Self {
            process_identifiers: Arc::default(),
            exited: Arc::default(),
            avd_home: avd_home.into(),
            sound_owner: None,
        }
    }

    /// Names the Trail that plays the sound of the Emulators this launcher starts
    /// ([`AndroidEmulatorHostSound`]); without one each Emulator plays its own.
    pub fn with_sound_owner(mut self, owner: impl Into<String>) -> Self {
        self.sound_owner = Some(owner.into());
        self
    }

    fn open_log(path: &Path) -> Option<(std::fs::File, std::fs::File)> {
        let opened = std::fs::File::create(path).and_then(|file| Ok((file.try_clone()?, file)));
        opened
            .inspect_err(|_| {
                LOG.debug("Emulator output log could not be created", &[("path", LogValue::private(path.display()))]);
            })
            .ok()
    }

    /// `true` when `process_identifier` was still the AVD's last Emulator.
    fn remove(
        process_identifiers: &Mutex<HashMap<String, u32>>,
        avd_name: &str,
        process_identifier: Option<u32>,
    ) -> bool {
        let mut identifiers = process_identifiers.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(process_identifier) = process_identifier
            && identifiers.get(avd_name) == Some(&process_identifier)
        {
            identifiers.remove(avd_name);
            return true;
        }
        false
    }
}

#[async_trait]
impl AndroidEmulatorLaunching for LocalAndroidEmulatorLauncher {
    async fn launch(
        &self,
        executable_path: &Path,
        avd_name: &str,
        cold_boot: bool,
    ) -> TrailResult<AndroidEmulatorBootMode> {
        // The snapshot is the state the last stop left (Trail saves it right before stopping the
        // Emulator), so every boot restores it. After a crash it is the last clean stop: what
        // changed since is lost, nothing older.
        let boot_mode = if !cold_boot && AndroidEmulatorQuickbootSnapshot::exists(avd_name, &self.avd_home) {
            AndroidEmulatorBootMode::Snapshot
        } else {
            AndroidEmulatorBootMode::Cold
        };
        // The camera scene reloads live only if the AVD loaded `environment.ini` at boot.
        AndroidEmulatorEnvironmentFile::for_avd(avd_name, &self.avd_home).prepare_for_boot()?;
        let gpu = AndroidEmulatorGpuMode::current();
        LOG.notice(
            "Android Emulator GPU mode",
            &[
                ("avd", LogValue::private(avd_name)),
                ("gpu", LogValue::public(gpu.argument())),
                ("reason", LogValue::public(gpu.reason())),
            ],
        );
        let arguments = AndroidEmulatorLaunchArguments::make(
            avd_name,
            AndroidEmulatorLaunchArguments::free_loopback_port()?,
            boot_mode,
            gpu,
        );
        let mut command =
            tokio::process::Command::from(trail_host::process::detached_command(executable_path.as_os_str()));
        // The Emulator starts an adb server when it finds none.
        command.args(&arguments).envs(mdns_overrides()).stdin(Stdio::null());
        if let Some(owner) = &self.sound_owner {
            command.envs(AndroidEmulatorHostSound::environment(owner));
        }
        // The Emulator says whether it restored the snapshot on its own output; a file beside the
        // AVD keeps that for `restored_snapshot` (no log file: the output is dropped).
        let log = AndroidEmulatorQuickbootSnapshot::log_url(avd_name, &self.avd_home);
        match Self::open_log(&log) {
            Some((output, error)) => command.stdout(output).stderr(error),
            None => command.stdout(Stdio::null()).stderr(Stdio::null()),
        };
        // The Emulator outlives this process on purpose: never killed when its handle goes away.
        command.kill_on_drop(false);

        SpawnLedger::shared().record_start(&executable_path.to_string_lossy(), &arguments);
        let mut child = command.spawn().map_err(|_| {
            TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator process could not be started.",
            )
            .retryable(true)
            .detail("avd", avd_name)
        })?;
        let process_identifier = child.id();
        self.exited.lock().unwrap_or_else(PoisonError::into_inner).remove(avd_name);
        if let Some(process_identifier) = process_identifier {
            self.process_identifiers
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(avd_name.to_owned(), process_identifier);
        }
        // Reaps the process when it exits and forgets its pid; dropped with the runtime, which
        // leaves the Emulator running.
        let identifiers = self.process_identifiers.clone();
        let exited = self.exited.clone();
        let name = avd_name.to_owned();
        tokio::spawn(async move {
            match child.wait().await {
                Ok(status) => LOG.notice(
                    "Android Emulator process ended",
                    &[("avd", LogValue::private(&name)), ("status", LogValue::public(status.code().unwrap_or(-1)))],
                ),
                Err(error) => {
                    LOG.debug("Emulator process exit not observed", &[("error", LogValue::private(error))]);
                    Self::remove(&identifiers, &name, process_identifier);
                    return;
                }
            }
            if Self::remove(&identifiers, &name, process_identifier) {
                exited.lock().unwrap_or_else(PoisonError::into_inner).insert(name);
            }
        });
        Ok(boot_mode)
    }

    async fn restored_snapshot(&self, avd_name: &str) -> Option<bool> {
        let log = AndroidEmulatorQuickbootSnapshot::log_url(avd_name, &self.avd_home);
        let text = std::fs::read_to_string(&log)
            .inspect_err(|error| LOG.debug("Emulator output log unreadable", &[("error", LogValue::private(error))]))
            .ok()?;
        AndroidEmulatorQuickbootSnapshot::restored(&text)
    }

    async fn process_identifier(&self, avd_name: &str) -> Option<u32> {
        self.process_identifiers.lock().unwrap_or_else(PoisonError::into_inner).get(avd_name).copied()
    }

    async fn closed_early(&self, avd_name: &str) -> bool {
        if !self.exited.lock().unwrap_or_else(PoisonError::into_inner).contains(avd_name) {
            return false;
        }
        // An Emulator refuses an AVD that another one already runs: that one is still coming up.
        emulator_discovery_directory()
            .is_none_or(|directory| endpoint_for_avd(avd_name, &directory, &process_is_alive).is_none())
    }

    async fn end_process(&self, avd_name: &str, grace: Duration) -> bool {
        let Some(directory) = emulator_discovery_directory() else { return false };
        let Some(running) = endpoint_for_avd(avd_name, &directory, &process_is_alive) else { return false };
        // An AVD of the same name under another AVD home is someone else's.
        let folder = avd_folder(avd_name, &self.avd_home);
        if running.avd_directory.is_some_and(|other| !same_folder(&other, &folder)) {
            return false;
        }
        let clock = ContinuousRuntimeClock;
        if wait_for_exit(running.process_id, grace, &clock).await {
            return false;
        }
        let ended =
            end_process(running.process_id) && wait_for_exit(running.process_id, FORCED_EXIT_LIMIT, &clock).await;
        LOG.warning(
            "Android Emulator process ended by force",
            &[
                ("avd", LogValue::private(avd_name)),
                ("pid", LogValue::public(running.process_id)),
                ("ended", LogValue::public(ended)),
            ],
        );
        ended
    }
}

fn same_folder(one: &Path, other: &Path) -> bool {
    match (one.canonicalize(), other.canonicalize()) {
        (Ok(one), Ok(other)) => one == other,
        _ => one == other,
    }
}

/// How the Emulator draws.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidEmulatorGpuMode {
    /// On the computer's GPU.
    Host,
    /// What the Emulator picks without a window, a software renderer: the GPU is out of reach without
    /// a display.
    WithoutDisplay,
    /// The same, on a computer that has no GPU.
    WithoutGpu,
}

impl AndroidEmulatorGpuMode {
    pub fn current() -> Self {
        Self::on(cfg!(target_os = "linux"), std::env::var_os("DISPLAY").as_deref(), trail_host::has_gpu())
    }

    /// With `host` and no GPU to reach, the Emulator's renderer never starts and the boot hangs. On
    /// Linux it reaches the GPU through X11, even with `-no-window`; elsewhere the GPU needs no
    /// display.
    fn on(linux: bool, display: Option<&std::ffi::OsStr>, has_gpu: bool) -> Self {
        if linux && display.is_none_or(std::ffi::OsStr::is_empty) {
            Self::WithoutDisplay
        } else if has_gpu {
            Self::Host
        } else {
            Self::WithoutGpu
        }
    }

    fn argument(self) -> &'static str {
        match self {
            Self::Host => "host",
            Self::WithoutDisplay | Self::WithoutGpu => "auto",
        }
    }

    fn reason(self) -> &'static str {
        match self {
            Self::Host => "available",
            Self::WithoutDisplay => "noDisplay",
            Self::WithoutGpu => "noGpu",
        }
    }
}

/// The Emulator's command line. It is a contract: the same arguments in the same order on every
/// boot, so a snapshot saved by one boot restores on the next.
pub struct AndroidEmulatorLaunchArguments;

impl AndroidEmulatorLaunchArguments {
    /// `-no-metrics`: emulator 37.x warns that its usage-metrics question "will turn into a
    /// one-time blocking prompt" (measured); a headless boot can never answer it.
    ///
    /// `-gpu host`: with `-no-window` the default `auto` picks a software renderer (lavapipe /
    /// SwiftShader), so every app draws on the host CPU. Measured on API 36, SystemUI shade: 72%
    /// janky frames, median 57 ms → 12% janky, median 17 ms (60 fps) with the host GPU (gfxstream
    /// on Metal); cold boot 28 s → 19 s. The mirror reads the Emulator's own composited frames over
    /// gRPC, which the host renderer produces too. `AndroidEmulatorGpuMode` says where it is not
    /// possible.
    ///
    /// `-camera-back virtualscene`: the back camera renders the AVD environment scene, which Trail
    /// switches live over gRPC (`AndroidEmulatorCameraScene`); no source needs a reboot.
    ///
    /// Audio stays on (`-no-audio` would leave `streamAudio` with nothing to send); who plays it on
    /// the host is decided by [`AndroidEmulatorHostSound`]. Input stays off: without
    /// `-allow-host-audio` the Emulator zeroes the Mac's microphone.
    ///
    /// `-grpc <port> -grpc-use-token`: the Emulator mints a token and writes it, with the port, to
    /// its own discovery file; Trail reads both from there. Without the flag the endpoint expects an
    /// Android Studio JWT.
    ///
    /// Snapshots: a cold boot passes `-no-snapshot-load`; a boot from the saved snapshot passes
    /// `-snapshot`. Both keep `-no-snapshot-save`: the Emulator never saves on its own exit, Trail
    /// saves `AndroidEmulatorQuickbootSnapshot::NAME` itself right before it stops the Emulator, so
    /// the snapshot is the state the user left. The restore needs the same hardware arguments as
    /// the save (camera, GPU, audio).
    pub fn make(
        avd_name: &str,
        grpc_port: u16,
        boot_mode: AndroidEmulatorBootMode,
        gpu: AndroidEmulatorGpuMode,
    ) -> Vec<String> {
        let snapshot: &[&str] = match boot_mode {
            AndroidEmulatorBootMode::Cold => &["-no-snapshot-load"],
            AndroidEmulatorBootMode::Snapshot => &["-snapshot", AndroidEmulatorQuickbootSnapshot::NAME],
        };
        let mut arguments: Vec<String> = vec!["-avd".into(), avd_name.into()];
        arguments.extend(["-camera-back".into(), AndroidEmulatorCameraScene::CAMERA_BACK_VALUE.into()]);
        arguments.extend(["-grpc".into(), grpc_port.to_string(), "-grpc-use-token".into()]);
        arguments.extend(["-no-window", "-gpu", gpu.argument()].map(String::from));
        arguments.extend(snapshot.iter().map(|argument| (*argument).to_owned()));
        arguments.extend(["-no-snapshot-save", "-no-metrics"].map(String::from));
        arguments
    }

    /// A TCP port free on 127.0.0.1 right now (the kernel picks it). Each Emulator gets its own, so
    /// two AVDs never collide on the 8554 default.
    pub fn free_loopback_port() -> TrailResult<u16> {
        let listener = std::net::TcpListener::bind(("127.0.0.1", 0)).map_err(|_| Self::port_unavailable())?;
        let address = listener.local_addr().map_err(|_| Self::port_unavailable())?;
        Ok(address.port())
    }

    fn port_unavailable() -> TrailError {
        TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "No local port is free for the Android Emulator control endpoint.",
        )
        .retryable(true)
        .detail("operation", "grpc-port")
    }
}

/// The quickboot snapshot Trail keeps per AVD: saved when Trail stops the Emulator, restored by the
/// next boot.
pub struct AndroidEmulatorQuickbootSnapshot;

impl AndroidEmulatorQuickbootSnapshot {
    pub const NAME: &'static str = "trail-quickboot";

    pub(crate) fn folder(avd_name: &str, avd_home: &Path) -> PathBuf {
        crate::files::avd_installation_folder(avd_name, avd_home).join("snapshots").join(Self::NAME)
    }

    pub(crate) fn exists(avd_name: &str, avd_home: &Path) -> bool {
        Self::folder(avd_name, avd_home).join("snapshot.pb").exists()
    }

    /// Drops the snapshot, so the next boot is cold and saves a new one.
    pub(crate) fn discard(avd_name: &str, avd_home: &Path) {
        match std::fs::remove_dir_all(Self::folder(avd_name, avd_home)) {
            Ok(()) => {}
            // Nothing to drop.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => LOG.debug(
                "Quickboot snapshot could not be discarded",
                &[("avd", LogValue::private(avd_name)), ("error", LogValue::private(error))],
            ),
        }
    }

    pub(crate) fn log_url(avd_name: &str, avd_home: &Path) -> PathBuf {
        crate::files::avd_installation_folder(avd_name, avd_home).join("trail-emulator.log")
    }

    /// Reads the Emulator's own account of the boot: it prints this line once the snapshot is
    /// loaded (and `Failed to load snapshot` when it refuses it). On Windows the Emulator keeps the end of
    /// its output to itself until it exits: there, neither line says nothing.
    pub(crate) fn restored(emulator_output: &str) -> Option<bool> {
        if emulator_output.contains("Successfully loaded snapshot") {
            return Some(true);
        }
        (!cfg!(windows) || emulator_output.contains("Failed to load snapshot")).then_some(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launch_arguments_boot_virtualscene_with_a_token_grpc_endpoint() {
        let arguments = AndroidEmulatorLaunchArguments::make(
            "Pixel_9",
            8600,
            AndroidEmulatorBootMode::Cold,
            AndroidEmulatorGpuMode::Host,
        );

        assert_eq!(&arguments[..2], ["-avd", "Pixel_9"]);
        let after = |flag: &str| {
            arguments.iter().position(|argument| argument == flag).map(|index| arguments[index + 1].as_str())
        };
        assert_eq!(after("-camera-back"), Some("virtualscene"));
        assert_eq!(after("-grpc"), Some("8600"));
        for flag in ["-grpc-use-token", "-no-window", "-no-metrics"] {
            assert!(arguments.iter().any(|argument| argument == flag), "{flag}");
        }
        // The device's sound plays on the Mac (TalkBack's speech); the Mac's microphone stays out.
        assert!(!arguments.iter().any(|argument| argument == "-no-audio"));
        assert!(!arguments.iter().any(|argument| argument == "-allow-host-audio"));
        assert!(!arguments.iter().any(|argument| argument.starts_with("imagefile:") || argument.starts_with("webcam")));
    }

    #[test]
    fn the_gpu_is_left_out_without_one_and_on_linux_without_a_display() {
        use std::ffi::OsStr;
        let on = AndroidEmulatorGpuMode::on;
        assert_eq!(on(false, None, true), AndroidEmulatorGpuMode::Host);
        assert_eq!(on(false, None, false), AndroidEmulatorGpuMode::WithoutGpu);
        assert_eq!(on(true, Some(OsStr::new(":0")), true), AndroidEmulatorGpuMode::Host);
        assert_eq!(on(true, Some(OsStr::new("")), true), AndroidEmulatorGpuMode::WithoutDisplay);
        assert_eq!(on(true, None, true), AndroidEmulatorGpuMode::WithoutDisplay);
        let arguments = AndroidEmulatorLaunchArguments::make(
            "Pixel_9",
            8600,
            AndroidEmulatorBootMode::Cold,
            AndroidEmulatorGpuMode::WithoutGpu,
        );
        assert!(arguments.windows(2).any(|pair| pair == ["-gpu", "auto"]));
    }

    #[test]
    fn the_command_line_is_the_same_byte_for_byte() {
        assert_eq!(
            AndroidEmulatorLaunchArguments::make(
                "Pixel_9",
                8600,
                AndroidEmulatorBootMode::Snapshot,
                AndroidEmulatorGpuMode::Host
            ),
            [
                "-avd",
                "Pixel_9",
                "-camera-back",
                "virtualscene",
                "-grpc",
                "8600",
                "-grpc-use-token",
                "-no-window",
                "-gpu",
                "host",
                "-snapshot",
                "trail-quickboot",
                "-no-snapshot-save",
                "-no-metrics",
            ]
        );
        assert_eq!(
            AndroidEmulatorLaunchArguments::make(
                "Pixel_9",
                8600,
                AndroidEmulatorBootMode::Cold,
                AndroidEmulatorGpuMode::Host
            ),
            [
                "-avd",
                "Pixel_9",
                "-camera-back",
                "virtualscene",
                "-grpc",
                "8600",
                "-grpc-use-token",
                "-no-window",
                "-gpu",
                "host",
                "-no-snapshot-load",
                "-no-snapshot-save",
                "-no-metrics",
            ]
        );
    }

    #[test]
    fn a_snapshot_boot_restores_the_quickboot_snapshot_and_never_saves_on_exit() {
        let cold = AndroidEmulatorLaunchArguments::make(
            "Pixel_9",
            8600,
            AndroidEmulatorBootMode::Cold,
            AndroidEmulatorGpuMode::Host,
        );
        let quick = AndroidEmulatorLaunchArguments::make(
            "Pixel_9",
            8600,
            AndroidEmulatorBootMode::Snapshot,
            AndroidEmulatorGpuMode::Host,
        );
        let after = |arguments: &[String], flag: &str| {
            arguments.iter().position(|argument| argument == flag).map(|index| arguments[index + 1].clone())
        };

        assert!(cold.iter().any(|argument| argument == "-no-snapshot-load"));
        assert!(!cold.iter().any(|argument| argument == "-snapshot"));
        assert_eq!(after(&quick, "-snapshot").as_deref(), Some(AndroidEmulatorQuickbootSnapshot::NAME));
        assert!(!quick.iter().any(|argument| argument == "-no-snapshot-load"));
        // The hardware arguments are the same in both, so the restore matches the save.
        for arguments in [&cold, &quick] {
            assert!(arguments.iter().any(|argument| argument == "-no-snapshot-save"));
            assert_eq!(after(arguments, "-camera-back").as_deref(), Some("virtualscene"));
            assert_eq!(after(arguments, "-gpu").as_deref(), Some("host"));
        }
    }

    #[test]
    fn a_free_loopback_port_is_positive() {
        let port = AndroidEmulatorLaunchArguments::free_loopback_port().unwrap();
        assert!(port > 0);
    }

    #[test]
    fn the_snapshot_lives_in_the_avd_folder_and_is_dropped_whole() {
        let home = tempfile::tempdir().unwrap();
        let folder = AndroidEmulatorQuickbootSnapshot::folder("Pixel", home.path());
        assert_eq!(folder, home.path().join("Pixel.avd/snapshots/trail-quickboot"));
        assert!(!AndroidEmulatorQuickbootSnapshot::exists("Pixel", home.path()));
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("snapshot.pb"), [1]).unwrap();
        assert!(AndroidEmulatorQuickbootSnapshot::exists("Pixel", home.path()));
        AndroidEmulatorQuickbootSnapshot::discard("Pixel", home.path());
        assert!(!folder.exists());
        // Dropping it again finds nothing and is not an error.
        AndroidEmulatorQuickbootSnapshot::discard("Pixel", home.path());
        assert_eq!(
            AndroidEmulatorQuickbootSnapshot::log_url("Pixel", home.path()),
            home.path().join("Pixel.avd/trail-emulator.log")
        );
    }

    #[test]
    fn the_emulator_output_says_whether_the_snapshot_was_restored() {
        let restored = AndroidEmulatorQuickbootSnapshot::restored;
        assert_eq!(restored("INFO | Successfully loaded snapshot 'trail-quickboot'"), Some(true));
        assert_eq!(restored("WARNING | Failed to load snapshot 'trail-quickboot'"), Some(false));
        assert_eq!(
            restored("INFO | Loading snapshot 'trail-quickboot'..."),
            if cfg!(windows) { None } else { Some(false) }
        );
    }
}
