//! One small command-line tool that runs inside a booted Simulator (`simctl spawn`), built on the
//! host from a source bundled with Trail and kept in the data directory.
//!
//! A guest tool reaches what the host cannot: process-local settings (accessibility) and system
//! services that answer only a guest client (BulletinBoard). In a Simulator a guest process gets
//! its entitlements from its `__TEXT,__entitlements` section, so a tool that needs one embeds it
//! at link time.

use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use tokio::sync::watch;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{
    IosSimulatorConfiguration, SharedCommandExecutor, SimulatorCommand, SimulatorCommandTermination,
};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Ios, "guest-helper");

const DEFAULT_RUN_TIMEOUT: Duration = Duration::from_secs(10);
const BUILD_STEP_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosSimulatorGuestHelperRecipe {
    /// The executable's name; its source is `<name>.m`.
    pub name: &'static str,
    /// The bundled Objective-C source; `None` when there is none, which fails the build with a
    /// clear error.
    pub source: Option<&'static str>,
    /// Cache directory suffix; bump it when the source or the recipe changes.
    pub version: &'static str,
    pub frameworks: &'static [&'static str],
    /// Entitlement keys set to true in the tool's `__TEXT,__entitlements` section.
    pub entitlements: &'static [&'static str],
    pub deployment_target: &'static str,
}

impl IosSimulatorGuestHelperRecipe {
    pub const DEFAULT_DEPLOYMENT_TARGET: &'static str = "15.0";

    /// The `__TEXT,__entitlements` payload, an XML property list.
    pub fn entitlements_property_list(&self) -> String {
        let keys: String = self.entitlements.iter().map(|key| format!("<key>{key}</key><true/>")).collect();
        format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\
             <!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\
             <plist version=\"1.0\"><dict>{keys}</dict></plist>"
        )
    }
}

/// What one guest tool run answered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosSimulatorGuestHelperResult {
    pub exit_code: Option<i32>,
    pub standard_output: String,
    pub standard_error: String,
}

impl IosSimulatorGuestHelperResult {
    pub fn succeeded(&self) -> bool {
        self.exit_code == Some(0)
    }
}

type BuildOutcome = watch::Receiver<Option<TrailResult<String>>>;

#[derive(Default)]
struct BuildState {
    path: Option<String>,
    building: Option<BuildOutcome>,
}

struct Inner {
    recipe: IosSimulatorGuestHelperRecipe,
    configuration: IosSimulatorConfiguration,
    command_executor: SharedCommandExecutor,
    run_timeout: Duration,
    state: Mutex<BuildState>,
}

/// Builds a guest tool once (per recipe, per data directory) and runs it in a Simulator. Clones
/// share the build.
#[derive(Clone)]
pub struct IosSimulatorGuestHelper {
    inner: Arc<Inner>,
}

impl IosSimulatorGuestHelper {
    pub fn new(
        recipe: IosSimulatorGuestHelperRecipe,
        configuration: IosSimulatorConfiguration,
        command_executor: SharedCommandExecutor,
    ) -> Self {
        Self::with_run_timeout(recipe, configuration, command_executor, DEFAULT_RUN_TIMEOUT)
    }

    pub fn with_run_timeout(
        recipe: IosSimulatorGuestHelperRecipe,
        configuration: IosSimulatorConfiguration,
        command_executor: SharedCommandExecutor,
        run_timeout: Duration,
    ) -> Self {
        Self {
            inner: Arc::new(Inner { recipe, configuration, command_executor, run_timeout, state: Mutex::default() }),
        }
    }

    pub fn recipe(&self) -> &IosSimulatorGuestHelperRecipe {
        &self.inner.recipe
    }

    /// Runs the tool in the Simulator; a non-zero exit is returned, not an error, so each caller
    /// says what that exit means for its domain.
    pub async fn run(&self, device_udid: &str, arguments: &[String]) -> TrailResult<IosSimulatorGuestHelperResult> {
        let helper = self.ensure_built().await?;
        let mut command_arguments = vec!["simctl".to_owned(), "spawn".to_owned(), device_udid.to_owned(), helper];
        command_arguments.extend_from_slice(arguments);
        let result = self
            .inner
            .command_executor
            .run(
                SimulatorCommand::new(self.inner.configuration.xcrun_path.clone(), command_arguments)
                    .output_limit_bytes(1_024 * 1_024),
                self.inner.run_timeout,
            )
            .await?;
        Ok(IosSimulatorGuestHelperResult {
            exit_code: match result.termination {
                SimulatorCommandTermination::Exited(code) => Some(code),
                SimulatorCommandTermination::Signaled(_) => None,
            },
            standard_output: result.standard_output.trim().to_owned(),
            standard_error: result.standard_error.trim().to_owned(),
        })
    }

    /// The built executable's path in the data directory, building it on first use. A build that
    /// started runs to its end even when its caller stops waiting.
    pub async fn ensure_built(&self) -> TrailResult<String> {
        let mut outcome = {
            let mut state = self.state();
            if let Some(path) = state.path.as_ref().filter(|path| is_executable(Path::new(path))) {
                return Ok(path.clone());
            }
            match &state.building {
                Some(building) => building.clone(),
                None => {
                    let (sender, receiver) = watch::channel(None);
                    state.building = Some(receiver.clone());
                    let helper = self.clone();
                    tokio::spawn(async move {
                        let built = helper.build().await;
                        {
                            let mut state = helper.state();
                            state.building = None;
                            if let Ok(path) = &built {
                                state.path = Some(path.clone());
                            }
                        }
                        // Nobody may be waiting any more.
                        let _ = sender.send(Some(built));
                    });
                    receiver
                }
            }
        };
        let built = outcome.wait_for(Option::is_some).await.map(|value| value.clone());
        built.ok().flatten().unwrap_or_else(|| Err(self.build_failed("the build ended without a result")))
    }

    fn state(&self) -> MutexGuard<'_, BuildState> {
        self.inner.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn build_failed(&self, cause: impl Into<String>) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            format!("The iOS Simulator helper {} could not be built.", self.inner.recipe.name),
        )
        .detail("cause", cause.into())
    }

    async fn build(&self) -> TrailResult<String> {
        let recipe = self.inner.recipe;
        let name = recipe.name;
        let directory =
            self.inner.configuration.data_directory.join("helpers").join(format!("{name}-{}", recipe.version));
        fs::create_dir_all(&directory).map_err(|error| self.build_failed(error.to_string()))?;
        let output = directory.join(name);
        let output_path = output.to_string_lossy().into_owned();
        if is_executable(&output) {
            return Ok(output_path);
        }
        let Some(source_text) = recipe.source else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                format!("The bundled iOS Simulator helper source {name}.m is missing."),
            ));
        };
        let token = uuid::Uuid::new_v4();
        let staging = Staging(directory.join(format!(".{name}-{token}")));
        let entitlements = Staging(directory.join(format!(".{name}-{token}.entitlements")));
        let source = Staging(directory.join(format!(".{name}-{token}.m")));
        fs::write(&source.0, source_text).map_err(|error| self.build_failed(error.to_string()))?;

        let xcrun = &self.inner.configuration.xcrun_path;
        let sdk = self.successful_output(xcrun, ["--sdk", "iphonesimulator", "--show-sdk-path"]).await?;
        let clang = self.successful_output(xcrun, ["--sdk", "iphonesimulator", "--find", "clang"]).await?;
        let architecture = if cfg!(target_arch = "aarch64") { "arm64" } else { "x86_64" };
        let target = format!("{architecture}-apple-ios{}-simulator", recipe.deployment_target);
        let mut arguments: Vec<String> =
            ["-isysroot", &sdk, "-arch", architecture, "-target", &target, "-fobjc-arc"].map(str::to_owned).into();
        for framework in recipe.frameworks {
            arguments.extend(["-framework".to_owned(), (*framework).to_owned()]);
        }
        if !recipe.entitlements.is_empty() {
            fs::write(&entitlements.0, recipe.entitlements_property_list())
                .map_err(|error| self.build_failed(error.to_string()))?;
            arguments.extend(
                ["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__entitlements", "-Xlinker"]
                    .map(str::to_owned),
            );
            arguments.push(entitlements.0.to_string_lossy().into_owned());
        }
        let staged = staging.0.to_string_lossy().into_owned();
        arguments.extend(["-o".to_owned(), staged.clone(), source.0.to_string_lossy().into_owned()]);
        self.successful_output(&clang, arguments).await?;
        self.successful_output("/usr/bin/codesign", ["-s", "-", "-f", &staged]).await?;
        if !is_executable(&staging.0) {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                format!("The iOS Simulator helper {name} build produced no executable."),
            ));
        }
        // A hard link never replaces a file that is there.
        if let Err(error) = fs::hard_link(&staging.0, &output) {
            // Another daemon published the same build first; theirs is as good as ours.
            if !is_executable(&output) {
                return Err(self.build_failed(error.to_string()));
            }
            LOG.debug(
                "Guest helper was published concurrently",
                &[("name", LogValue::private(name)), ("cause", LogValue::error(&error))],
            );
        }
        Ok(output_path)
    }

    async fn successful_output<S: Into<String>>(
        &self,
        executable: &str,
        arguments: impl IntoIterator<Item = S> + Send,
    ) -> TrailResult<String> {
        let command = SimulatorCommand::new(executable, arguments).output_limit_bytes(4 * 1_024 * 1_024);
        let result = self.inner.command_executor.run(command, BUILD_STEP_TIMEOUT).await?;
        if !result.termination.succeeded() {
            return Err(self.build_failed(result.standard_error));
        }
        Ok(result.standard_output.trim().to_owned())
    }
}

/// A file of one build, removed when the build ends.
struct Staging(PathBuf);

impl Drop for Staging {
    fn drop(&mut self) {
        match fs::remove_file(&self.0) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => LOG.debug(
                "Guest helper staging cleanup failed",
                &[("path", LogValue::private(self.0.display())), ("cause", LogValue::error(&error))],
            ),
        }
    }
}

fn is_executable(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|metadata| metadata.is_file() && metadata.permissions().mode() & 0o111 != 0)
}
