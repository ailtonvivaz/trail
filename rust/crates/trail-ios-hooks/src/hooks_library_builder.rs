use std::fmt::Write as _;
use std::fs::DirBuilder;
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use sha2::{Digest as _, Sha256};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{SharedCommandExecutor, SimulatorCommand};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Ios, "hooks.builder");

/// The iOS version the hooks are built for.
pub const HOOKS_DEPLOYMENT_TARGET: &str = "17.0";
pub const HOOKS_SOURCE_FILES: [&str; 4] =
    ["TrailHooks.m", "TrailHooksGate.m", "TrailCameraHook.m", "TrailCameraFrame.c"];
const FRAMEWORKS: [&str; 9] = [
    "Foundation",
    "CFNetwork",
    "AVFoundation",
    "CoreMedia",
    "CoreVideo",
    "CoreImage",
    "CoreGraphics",
    "ImageIO",
    "QuartzCore",
];
/// Bumped when the build recipe changes without a source change.
const RECIPE_VERSION: &str = "1";
const LIBRARY_NAME: &str = "TrailHooks.dylib";

type Flight = Shared<BoxFuture<'static, TrailResult<PathBuf>>>;

struct Recipe {
    source_directory: PathBuf,
    cache_directory: PathBuf,
    xcrun_path: String,
    codesign_path: String,
    command_executor: SharedCommandExecutor,
    timeout: Duration,
}

/// Builds `TrailHooks.dylib` (network and camera hooks) straight from `ios/TrailHooks` and keeps it
/// in the data directory's cache.
///
/// The hooks are injected into the app under test with `DYLD_INSERT_LIBRARIES`. A cache entry is
/// keyed by the hook sources, the Simulator SDK, the architecture and the deployment target; it is
/// published by rename, so a reader never sees a partial build and two daemons building at once
/// both end with a valid entry.
#[derive(Clone)]
pub struct IosHooksLibraryBuilder {
    recipe: Arc<Recipe>,
    flight: Arc<Mutex<Option<Flight>>>,
}

impl IosHooksLibraryBuilder {
    pub fn new(
        source_directory: impl AsRef<Path>,
        cache_directory: impl AsRef<Path>,
        command_executor: SharedCommandExecutor,
    ) -> Self {
        Self::with_tools(
            source_directory,
            cache_directory,
            "/usr/bin/xcrun",
            "/usr/bin/codesign",
            command_executor,
            Duration::from_secs(180),
        )
    }

    pub fn with_tools(
        source_directory: impl AsRef<Path>,
        cache_directory: impl AsRef<Path>,
        xcrun_path: impl Into<String>,
        codesign_path: impl Into<String>,
        command_executor: SharedCommandExecutor,
        timeout: Duration,
    ) -> Self {
        Self {
            recipe: Arc::new(Recipe {
                source_directory: absolute(source_directory.as_ref()),
                cache_directory: absolute(cache_directory.as_ref()),
                xcrun_path: xcrun_path.into(),
                codesign_path: codesign_path.into(),
                command_executor,
                timeout,
            }),
            flight: Arc::default(),
        }
    }

    /// Cheap, for capability discovery: the sources travel with Trail and the toolchain is there.
    /// The build itself happens on first use (or the daemon's warm-up).
    pub fn can_provide(&self) -> bool {
        let recipe = &self.recipe;
        std::fs::metadata(&recipe.xcrun_path).is_ok_and(|info| info.is_file() && info.permissions().mode() & 0o111 != 0)
            && HOOKS_SOURCE_FILES.iter().all(|name| recipe.source_directory.join(name).exists())
    }

    /// The cached library for the current sources and SDK, built once when missing.
    pub async fn library(&self) -> TrailResult<PathBuf> {
        let flight = {
            let mut slot = self.flight.lock().unwrap_or_else(PoisonError::into_inner);
            slot.get_or_insert_with(|| {
                let (recipe, current) = (self.recipe.clone(), self.flight.clone());
                // A task of its own: the build goes on when the first caller stops waiting.
                let build = tokio::spawn(async move {
                    let result = recipe.resolve().await;
                    *current.lock().unwrap_or_else(PoisonError::into_inner) = None;
                    result
                });
                async move {
                    build.await.unwrap_or_else(|error| {
                        LOG.debug("The iOS hooks build task ended", &[("cause", LogValue::error(&error))]);
                        Err(unavailable("The iOS hooks library could not be built."))
                    })
                }
                .boxed()
                .shared()
            })
            .clone()
        };
        flight.await
    }
}

fn absolute(path: &Path) -> PathBuf {
    std::path::absolute(path).unwrap_or_else(|error| {
        LOG.debug("A hooks path stays relative", &[("cause", LogValue::error(&error))]);
        path.to_owned()
    })
}

impl Recipe {
    async fn resolve(&self) -> TrailResult<PathBuf> {
        let (sdk_path, sdk_version) = tokio::try_join!(
            self.output(["--sdk", "iphonesimulator", "--show-sdk-path"]),
            self.output(["--sdk", "iphonesimulator", "--show-sdk-build-version"]),
        )?;
        let key = self.cache_key(&sdk_version).map_err(file_failure)?;
        let entry = self.cache_directory.join(&key);
        let library = entry.join(LIBRARY_NAME);
        if library.exists() {
            return Ok(library);
        }
        DirBuilder::new().recursive(true).mode(0o700).create(&self.cache_directory).map_err(file_failure)?;
        let staging =
            Staging(self.cache_directory.join(format!(".build-{}", uuid::Uuid::new_v4().to_string().to_uppercase())));
        DirBuilder::new().create(&staging.0).map_err(file_failure)?;
        let output = staging.0.join(LIBRARY_NAME);
        self.step(self.compile_command(&sdk_path, &output), "compile").await?;
        let sign = SimulatorCommand::new(
            self.codesign_path.clone(),
            ["--force", "--sign", "-", "--timestamp=none", &output.to_string_lossy()],
        );
        self.step(sign, "sign").await?;
        if let Err(error) = std::fs::rename(&staging.0, &entry) {
            // Another daemon published the same key first: its entry is complete by construction.
            if !library.exists() {
                return Err(file_failure(error));
            }
            LOG.debug("iOS hooks entry already published by another builder", &[]);
        }
        LOG.debug("Built the iOS hooks library", &[("cache.key", LogValue::private(&key))]);
        Ok(library)
    }

    fn compile_command(&self, sdk_path: &str, output: &Path) -> SimulatorCommand {
        let source = |name: &str| self.source_directory.join(name).to_string_lossy().into_owned();
        let mut arguments: Vec<String> = [
            "--sdk",
            "iphonesimulator",
            "clang",
            "-fobjc-arc",
            "-fPIC",
            "-dynamiclib",
            "-isysroot",
            sdk_path,
            "-arch",
            host_architecture(),
        ]
        .map(str::to_owned)
        .to_vec();
        arguments.push(format!("-mios-simulator-version-min={HOOKS_DEPLOYMENT_TARGET}"));
        arguments.push("-I".to_owned());
        arguments.push(self.source_directory.to_string_lossy().into_owned());
        arguments.extend(HOOKS_SOURCE_FILES.iter().map(|name| source(name)));
        arguments.extend(FRAMEWORKS.iter().flat_map(|name| ["-framework".to_owned(), (*name).to_owned()]));
        arguments.push("-lobjc".to_owned());
        arguments.push("-Wl,-install_name,@rpath/TrailHooks.dylib".to_owned());
        arguments.push("-o".to_owned());
        arguments.push(output.to_string_lossy().into_owned());
        SimulatorCommand::new(self.xcrun_path.clone(), arguments).output_limit_bytes(1_024 * 1_024)
    }

    async fn output(&self, arguments: [&str; 3]) -> TrailResult<String> {
        let command = SimulatorCommand::new(self.xcrun_path.clone(), arguments).output_limit_bytes(64 * 1_024);
        let result = self.command_executor.run(command, self.timeout).await?;
        let value = result.standard_output.trim();
        if !result.termination.succeeded() || value.is_empty() {
            return Err(unavailable("The iOS Simulator SDK is unavailable to build the hooks."));
        }
        Ok(value.to_owned())
    }

    fn cache_key(&self, sdk_version: &str) -> std::io::Result<String> {
        let mut hasher = Sha256::new();
        for part in [RECIPE_VERSION, sdk_version, host_architecture(), HOOKS_DEPLOYMENT_TARGET] {
            hasher.update(part.as_bytes());
            hasher.update([0]);
        }
        let mut names: Vec<String> = HOOKS_SOURCE_FILES.map(str::to_owned).to_vec();
        for entry in std::fs::read_dir(&self.source_directory)? {
            if let Ok(name) = entry?.file_name().into_string()
                && name.ends_with(".h")
            {
                names.push(name);
            }
        }
        names.sort();
        for name in names {
            hasher.update(name.as_bytes());
            hasher.update([0]);
            hasher.update(std::fs::read(self.source_directory.join(&name))?);
        }
        Ok(hasher.finalize().iter().fold(String::new(), |mut key, byte| {
            // Writing to a `String` cannot fail.
            let _ = write!(key, "{byte:02x}");
            key
        }))
    }

    async fn step(&self, command: SimulatorCommand, what: &'static str) -> TrailResult<()> {
        let result = self.command_executor.run(command, self.timeout).await?;
        if result.termination.succeeded() {
            return Ok(());
        }
        let tail: String = {
            let skip = result.standard_error.chars().count().saturating_sub(2_000);
            result.standard_error.chars().skip(skip).collect()
        };
        LOG.debug(
            "iOS hooks build step failed",
            &[("step", LogValue::private(what)), ("stderr", LogValue::private(tail))],
        );
        Err(unavailable(&format!("The iOS hooks library could not be built ({what} failed).")))
    }
}

/// The folder a build is staged in, removed unless the rename already moved it.
struct Staging(PathBuf);

impl Drop for Staging {
    fn drop(&mut self) {
        if self.0.exists()
            && let Err(error) = std::fs::remove_dir_all(&self.0)
        {
            LOG.debug("Could not remove the iOS hooks staging directory", &[("cause", LogValue::error(&error))]);
        }
    }
}

fn host_architecture() -> &'static str {
    if cfg!(target_arch = "aarch64") { "arm64" } else { "x86_64" }
}

fn unavailable(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
}

fn file_failure(error: std::io::Error) -> TrailError {
    LOG.debug("The iOS hooks cache could not be used", &[("cause", LogValue::error(&error))]);
    unavailable("The iOS hooks library could not be built.")
}

#[cfg(test)]
#[path = "tests/hooks_library_builder.rs"]
mod tests;
