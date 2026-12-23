//! Trail Microphone, the virtual audio device a simulator reads to receive a file or speech.
//!
//! The app ships the driver built and signed. Without that copy (a daemon run from a build folder)
//! it is built on this Mac from `ios/TrailMicrophone` for each install. Core Audio loads it from
//! `/Library/Audio/Plug-Ins/HAL`. Installing and removing it need an administrator, so both run
//! only on an explicit request and show the macOS authorization prompt. Reading the status never
//! prompts.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use sha2::{Digest, Sha256};
use trail_base::{ContinuousRuntimeClock, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{SimulatorCommand, SimulatorCommandExecuting};
use trail_logging::{Area, LogValue, Logger};

use crate::{SilentOutputLevel, native};

static LOG: Logger = Logger::new(Area::Ios, "microphone.driver");

/// The `reason` of the error when the person dismisses the administrator prompt: not a failure.
pub const MICROPHONE_AUTHORIZATION_CANCELLED: &str = "authorization_cancelled";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrailMicrophoneDriverStatus {
    /// Core Audio lists the device, and it is the version this Trail carries.
    Installed,
    /// The driver is not installed.
    Missing,
    /// An older driver is installed. Install again to update it.
    Outdated,
    /// The current driver is installed, but Core Audio does not list it yet.
    NotLoaded,
}

/// Finds the Core Audio device of the installed driver.
pub type FindMicrophoneDevice = Arc<dyn Fn() -> Option<u32> + Send + Sync>;
/// Fails when the bundle is not signed as this process requires.
pub type VerifyDriverSignature = Arc<dyn Fn(&Path) -> io::Result<()> + Send + Sync>;

/// What the driver reaches the Mac through.
#[derive(Clone)]
pub struct TrailMicrophoneDriverDependencies {
    pub install_directory: PathBuf,
    pub xcrun_path: String,
    pub codesign_path: String,
    pub osascript_path: String,
    pub command_executor: Arc<dyn SimulatorCommandExecuting>,
    pub find_device: FindMicrophoneDevice,
    pub verify_signature: VerifyDriverSignature,
    pub clock: SharedClock,
}

impl TrailMicrophoneDriverDependencies {
    pub fn system(command_executor: Arc<dyn SimulatorCommandExecuting>) -> Self {
        Self {
            install_directory: PathBuf::from(TrailMicrophoneDriver::PLUGIN_DIRECTORY),
            xcrun_path: "/usr/bin/xcrun".to_owned(),
            codesign_path: "/usr/bin/codesign".to_owned(),
            osascript_path: "/usr/bin/osascript".to_owned(),
            command_executor,
            find_device: Arc::new(TrailMicrophoneDriver::device),
            verify_signature: Arc::new(TrailMicrophoneDriver::verify_signature),
            clock: ContinuousRuntimeClock::shared(),
        }
    }
}

pub struct TrailMicrophoneDriver {
    source_directory: PathBuf,
    prebuilt_bundle: Option<PathBuf>,
    cache_directory: PathBuf,
    dependencies: TrailMicrophoneDriverDependencies,
}

/// The private folder an install stages its copy in, removed on every way out.
struct Staging(PathBuf);

impl Drop for Staging {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.0) {
            LOG.debug("Could not remove the Trail Microphone build folder", &[("cause", LogValue::error(&error))]);
        }
    }
}

impl TrailMicrophoneDriver {
    pub const DEVICE_UID: &'static str = "app.vivaz.trail.microphone";
    /// The hidden, output-only device Trail plays into; what it gets comes back on Trail Microphone.
    pub const FEED_UID: &'static str = "app.vivaz.trail.microphone.feed";
    /// The output that discards what it gets: a simulator routed to it is silent on the Mac.
    pub const SILENT_UID: &'static str = "app.vivaz.trail.no-sound";
    /// The driver's `tlvl` property (see `TrailMicrophone.c`).
    const LEVELS: u32 = 0x746C_766C;
    pub const BUNDLE_NAME: &'static str = "TrailMicrophone.driver";
    pub const EXECUTABLE_NAME: &'static str = "TrailMicrophone";
    pub const SOURCE_FILES: [&'static str; 2] = ["TrailMicrophone.c", "Info.plist"];
    pub const PLUGIN_DIRECTORY: &'static str = "/Library/Audio/Plug-Ins/HAL";
    pub const VERSION_FILE: &'static str = "TrailSourceVersion";

    // `launchctl kickstart` is refused while System Integrity Protection is on; launchd starts
    // coreaudiod again right after it exits.
    const RESTART_CORE_AUDIO: &'static str = "/usr/bin/killall coreaudiod";

    pub fn new(
        source_directory: PathBuf,
        prebuilt_bundle: Option<PathBuf>,
        cache_directory: PathBuf,
        command_executor: Arc<dyn SimulatorCommandExecuting>,
    ) -> Self {
        let dependencies = TrailMicrophoneDriverDependencies::system(command_executor);
        Self::with_dependencies(source_directory, prebuilt_bundle, cache_directory, dependencies)
    }

    pub fn with_dependencies(
        source_directory: PathBuf,
        prebuilt_bundle: Option<PathBuf>,
        cache_directory: PathBuf,
        dependencies: TrailMicrophoneDriverDependencies,
    ) -> Self {
        Self { source_directory, prebuilt_bundle, cache_directory, dependencies }
    }

    /// The Core Audio device for Trail Microphone, when it is loaded.
    pub fn device() -> Option<u32> {
        native::device_for_uid(Self::DEVICE_UID)
    }

    /// The feed Trail plays into, when a driver that has it is loaded. Playing into a device
    /// without input never counts as using a microphone.
    pub fn feed_device() -> Option<u32> {
        native::device_for_uid(Self::FEED_UID)
    }

    /// The output nobody hears, when a driver that also reports what each process plays into it is
    /// loaded.
    pub fn silent_device() -> Option<u32> {
        native::device_for_uid(Self::SILENT_UID).filter(|device| native::has_property(*device, Self::LEVELS))
    }

    /// What each of the Mac's processes plays into the silent output. Reading it needs no
    /// permission.
    pub(crate) fn silent_levels() -> Vec<SilentOutputLevel> {
        let Some(device) = Self::silent_device() else { return Vec::new() };
        match native::property_numbers(device, Self::LEVELS) {
            Ok(clients) => SilentOutputLevel::by_process(&clients),
            Err(status) => {
                LOG.debug("Could not read the silent output's levels", &[("status", LogValue::public(status))]);
                Vec::new()
            }
        }
    }

    pub fn can_provide(&self) -> bool {
        self.shipped_bundle().is_some() || self.can_build()
    }

    fn can_build(&self) -> bool {
        Self::SOURCE_FILES.iter().all(|file| self.source_directory.join(file).exists())
    }

    /// The driver the app ships, when this Trail carries one.
    fn shipped_bundle(&self) -> Option<&Path> {
        let bundle = self.prebuilt_bundle.as_deref()?;
        bundle.join("Contents/MacOS").join(Self::EXECUTABLE_NAME).exists().then_some(bundle)
    }

    pub fn status(&self) -> TrailMicrophoneDriverStatus {
        let installed = self.destination();
        if !installed.exists() {
            return TrailMicrophoneDriverStatus::Missing;
        }
        match self.expected_version() {
            Some(current) if Self::version_of_bundle(&installed) == Some(current.clone()) => {}
            _ => return TrailMicrophoneDriverStatus::Outdated,
        }
        if (self.dependencies.find_device)().is_none() {
            TrailMicrophoneDriverStatus::NotLoaded
        } else {
            TrailMicrophoneDriverStatus::Installed
        }
    }

    fn destination(&self) -> PathBuf {
        self.dependencies.install_directory.join(Self::BUNDLE_NAME)
    }

    /// The version this Trail installs: the shipped driver's, or the sources' when it builds one.
    fn expected_version(&self) -> Option<String> {
        if let Some(shipped) = self.shipped_bundle() {
            return Self::version_of_bundle(shipped);
        }
        match self.cache_key() {
            Ok(key) => Some(key),
            Err(error) => {
                LOG.debug("Could not read the Trail Microphone sources", &[("cause", LogValue::error(&error))]);
                None
            }
        }
    }

    /// Installs the driver after an administrator approves, then restarts Core Audio, which
    /// interrupts sound on the Mac for a moment.
    pub async fn install(&self) -> TrailResult<TrailMicrophoneDriverStatus> {
        if !self.can_provide() {
            return Err(unavailable("The Trail Microphone driver is missing from this Trail."));
        }
        // Stage a private copy on every install: the shipped driver, checked to be signed like
        // this Trail, or one built from the sources. The administrator step copies it to a
        // directory only root can write and installs it only if every file still has the hash
        // recorded here, so nothing can swap it in between.
        let staging = self.make_staging_directory()?;
        let bundle = self.stage(&staging.0).await?;
        let manifest = Self::manifest(&bundle).map_err(files_error)?;
        let destination = self.destination();
        let install_directory = &self.dependencies.install_directory;
        let incoming = install_directory.join(format!(".{}.incoming", Self::BUNDLE_NAME));
        let quoted = |path: &Path| Self::quoted(&path.to_string_lossy());
        let commands = [
            "T=$(/usr/bin/mktemp -d /private/var/tmp/trail-microphone.XXXXXX)".to_owned(),
            // No step carries an ACL over: `chown` and `chmod` keep one, so an entry that lets
            // the user write would survive on the installed, root-owned driver.
            format!("/usr/bin/ditto --noqtn --noacl {} \"$T/b\"", quoted(&bundle)),
            "[ -z \"$(/usr/bin/find \"$T/b\" ! -type f ! -type d)\" ]".to_owned(),
            format!(
                "[ \"$(cd \"$T/b\" && /usr/bin/find . -type f -exec /usr/bin/shasum -a 256 {{}} + | LC_ALL=C /usr/bin/sort -k2)\" = {} ]",
                Self::quoted(&manifest)
            ),
            "/bin/chmod -R -N \"$T/b\"".to_owned(),
            "/usr/sbin/chown -R root:wheel \"$T/b\"".to_owned(),
            // A private build may be owner-only. Core Audio must load the root-owned copy,
            // and clients need to read its version after installation.
            "/bin/chmod -R u=rwX,go=rX \"$T/b\"".to_owned(),
            format!("/bin/chmod 755 \"$T/b/Contents/MacOS/{}\"", Self::EXECUTABLE_NAME),
            format!("/bin/mkdir -p {}", quoted(install_directory)),
            // Copy beside the installed driver first, so a failed copy keeps the old one.
            format!("/bin/rm -rf {}", quoted(&incoming)),
            format!("/usr/bin/ditto --noacl \"$T/b\" {}", quoted(&incoming)),
            format!("/bin/rm -rf {}", quoted(&destination)),
            format!("/bin/mv {} {}", quoted(&incoming), quoted(&destination)),
            "/bin/rm -rf \"$T\"".to_owned(),
            Self::RESTART_CORE_AUDIO.to_owned(),
        ];
        self.run_as_administrator(
            &commands,
            "Trail wants to install Trail Microphone, a virtual audio input for simulators.",
        )
        .await?;
        Ok(self.settle(true).await)
    }

    /// `shasum -a 256` lines for every file of the bundle, sorted by path as `sort -k2` does in
    /// the C locale. Anything but files and folders is refused.
    pub fn manifest(bundle: &Path) -> io::Result<String> {
        fn walk(root: &Path, directory: &Path, lines: &mut Vec<(Vec<u8>, String)>) -> io::Result<()> {
            for entry in std::fs::read_dir(directory)? {
                let path = entry?.path();
                let kind = std::fs::symlink_metadata(&path)?.file_type();
                if kind.is_dir() {
                    walk(root, &path, lines)?;
                } else if kind.is_file() {
                    let relative = path.strip_prefix(root).map_err(io::Error::other)?;
                    let relative = format!("./{}", relative.to_string_lossy());
                    let digest = hexadecimal(&Sha256::digest(std::fs::read(&path)?));
                    lines.push((relative.clone().into_bytes(), format!("{digest}  {relative}")));
                } else {
                    return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a file or a folder"));
                }
            }
            Ok(())
        }
        let root = std::fs::canonicalize(bundle)?;
        let mut lines = Vec::new();
        walk(&root, &root, &mut lines)?;
        lines.sort();
        Ok(lines.into_iter().map(|(_, line)| line).collect::<Vec<_>>().join("\n"))
    }

    fn make_staging_directory(&self) -> TrailResult<Staging> {
        use std::os::unix::fs::DirBuilderExt as _;
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&self.cache_directory).map_err(files_error)?;
        native::make_temporary_directory(&self.cache_directory.join("build.XXXXXX")).map(Staging).map_err(|error| {
            LOG.debug("Could not create the Trail Microphone build folder", &[("cause", LogValue::error(&error))]);
            unavailable("Trail Microphone could not prepare its build folder.")
        })
    }

    /// Removes the driver and restarts Core Audio.
    pub async fn remove(&self) -> TrailResult<TrailMicrophoneDriverStatus> {
        let destination = self.destination();
        if !destination.exists() {
            return Ok(TrailMicrophoneDriverStatus::Missing);
        }
        let commands = [
            format!("/bin/rm -rf {}", Self::quoted(&destination.to_string_lossy())),
            Self::RESTART_CORE_AUDIO.to_owned(),
        ];
        self.run_as_administrator(&commands, "Trail wants to remove Trail Microphone.").await?;
        Ok(self.settle(false).await)
    }

    /// Core Audio restarts in the background. Wait briefly for the device list to follow.
    async fn settle(&self, expecting_device: bool) -> TrailMicrophoneDriverStatus {
        let mut polls = 0;
        for _ in 0..40 {
            polls += 1;
            if (self.dependencies.find_device)().is_some() == expecting_device {
                break;
            }
            self.dependencies.clock.sleep_for(Duration::from_millis(250)).await;
        }
        let status = self.status();
        LOG.debug("Trail Microphone settled after Core Audio restarted", &[("polls", LogValue::public(polls))]);
        status
    }

    async fn run_as_administrator(&self, commands: &[String], prompt: &str) -> TrailResult<()> {
        let shell = commands.join(" && ");
        let script = format!(
            "do shell script {} with prompt {} with administrator privileges",
            Self::apple_script_string(&shell),
            Self::apple_script_string(prompt)
        );
        // The person types the password, so allow them time.
        let command = SimulatorCommand::new(self.dependencies.osascript_path.clone(), ["-e".to_owned(), script])
            .output_limit_bytes(64 * 1_024);
        let result = self.dependencies.command_executor.run(command, Duration::from_secs(300)).await?;
        if result.termination.succeeded() {
            return Ok(());
        }
        if result.standard_error.contains("-128") {
            return Err(unavailable("The administrator authorization was cancelled.")
                .retryable(true)
                .detail("reason", MICROPHONE_AUTHORIZATION_CANCELLED));
        }
        LOG.debug(
            "Trail Microphone installation step failed",
            &[("stderr", LogValue::private(suffix(&result.standard_error, 2_000)))],
        );
        Err(unavailable("Trail Microphone could not be changed. Check the administrator account and try again.")
            .retryable(true))
    }

    async fn stage(&self, staging: &Path) -> TrailResult<PathBuf> {
        let Some(shipped) = self.shipped_bundle() else { return self.build(staging).await };
        let bundle = staging.join(Self::BUNDLE_NAME);
        copy_tree(shipped, &bundle).map_err(files_error)?;
        if let Err(error) = (self.dependencies.verify_signature)(&bundle) {
            LOG.debug("Trail Microphone signature check failed", &[("cause", LogValue::error(&error))]);
            return Err(unavailable(
                "The Trail Microphone driver in this Trail is not signed by Trail. Reinstall Trail.",
            ));
        }
        Ok(bundle)
    }

    /// Checks the code signature of `bundle`. When this process is signed by a team, the driver
    /// must be signed by the same team with a certificate Apple issued; an unsigned or ad-hoc
    /// process (a development build) only requires a valid signature.
    pub fn verify_signature(bundle: &Path) -> io::Result<()> {
        native::verify_signature(bundle)
    }

    /// Builds the bundle for the current sources inside `staging`.
    async fn build(&self, staging: &Path) -> TrailResult<PathBuf> {
        let key = self.cache_key().map_err(files_error)?;
        let bundle = staging.join(Self::BUNDLE_NAME);
        let contents = bundle.join("Contents");
        let executable = contents.join("MacOS");
        let resources = contents.join("Resources");
        std::fs::create_dir_all(&executable)
            .and_then(|()| std::fs::copy(self.source_directory.join("Info.plist"), contents.join("Info.plist")))
            .and_then(|_| std::fs::create_dir_all(&resources))
            .and_then(|()| std::fs::write(resources.join(Self::VERSION_FILE), &key))
            .map_err(files_error)?;
        self.run(self.compile_command(&executable.join(Self::EXECUTABLE_NAME)), "compile").await?;
        let sign = SimulatorCommand::new(
            self.dependencies.codesign_path.clone(),
            ["--force", "--sign", "-", "--timestamp=none", &bundle.to_string_lossy()],
        );
        self.run(sign, "sign").await?;
        Ok(bundle)
    }

    pub fn compile_command(&self, output: &Path) -> SimulatorCommand {
        let source = self.source_directory.join("TrailMicrophone.c");
        SimulatorCommand::new(
            self.dependencies.xcrun_path.clone(),
            [
                "--sdk",
                "macosx",
                "clang",
                "-std=c17",
                "-O2",
                "-Wall",
                "-Werror",
                "-fblocks",
                "-bundle",
                "-fvisibility=hidden",
                "-arch",
                "arm64",
                "-arch",
                "x86_64",
                &source.to_string_lossy(),
                "-framework",
                "CoreAudio",
                "-framework",
                "CoreFoundation",
                "-o",
                &output.to_string_lossy(),
            ],
        )
        .output_limit_bytes(1_024 * 1_024)
    }

    async fn run(&self, command: SimulatorCommand, what: &str) -> TrailResult<()> {
        let result = self.dependencies.command_executor.run(command, Duration::from_secs(180)).await?;
        if result.termination.succeeded() {
            return Ok(());
        }
        LOG.debug(
            "Trail Microphone build step failed",
            &[("step", LogValue::private(what)), ("stderr", LogValue::private(suffix(&result.standard_error, 2_000)))],
        );
        Err(unavailable(format!("Trail Microphone could not be built ({what} failed).")))
    }

    /// The sources' version: SHA-256 over each file's name, a NUL and its bytes. The app's build
    /// script (`bundle-microphone-driver.sh`) records the same value in the driver it ships.
    fn cache_key(&self) -> io::Result<String> {
        let mut hasher = Sha256::new();
        for name in Self::SOURCE_FILES {
            hasher.update(name.as_bytes());
            hasher.update([0]);
            hasher.update(std::fs::read(self.source_directory.join(name))?);
        }
        Ok(hexadecimal(&hasher.finalize()))
    }

    /// The hash of the sources a bundle was built from, recorded beside it at build time.
    pub fn version_of_bundle(bundle: &Path) -> Option<String> {
        let marker = bundle.join("Contents/Resources").join(Self::VERSION_FILE);
        match std::fs::read(&marker) {
            Ok(data) => Some(String::from_utf8_lossy(&data).trim().to_owned()),
            Err(error) => {
                LOG.debug("Could not read a Trail Microphone version", &[("cause", LogValue::error(&error))]);
                None
            }
        }
    }

    pub fn quoted(path: &str) -> String {
        format!("'{}'", path.replace('\'', "'\\''"))
    }

    pub fn apple_script_string(value: &str) -> String {
        format!("\"{}\"", value.replace('\\', "\\\\").replace('"', "\\\""))
    }
}

fn unavailable(message: impl Into<String>) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message.into())
}

/// A file the install prepares could not be read or written.
fn files_error(error: io::Error) -> TrailError {
    LOG.debug("Could not prepare the Trail Microphone files", &[("cause", LogValue::error(&error))]);
    TrailError::new(TrailErrorCode::Internal, "Trail Microphone could not prepare its files.")
}

fn hexadecimal(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

/// The last `count` characters.
fn suffix(text: &str, count: usize) -> &str {
    match text.char_indices().rev().take(count).last() {
        Some((start, _)) => &text[start..],
        None => "",
    }
}

fn copy_tree(from: &Path, to: &Path) -> io::Result<()> {
    let kind = std::fs::symlink_metadata(from)?.file_type();
    if kind.is_symlink() {
        return std::os::unix::fs::symlink(std::fs::read_link(from)?, to);
    }
    if !kind.is_dir() {
        return std::fs::copy(from, to).map(drop);
    }
    std::fs::create_dir(to)?;
    for entry in std::fs::read_dir(from)? {
        let entry = entry?;
        copy_tree(&entry.path(), &to.join(entry.file_name()))?;
    }
    Ok(())
}
