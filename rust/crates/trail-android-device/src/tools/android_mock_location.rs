//! Simulated location on a physical Android device through the shell: the shell's own
//! mock-location app op plus test providers. No Runner. Physical only: the Emulator keeps its
//! console (`emu geo fix`).

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use futures_util::future::BoxFuture;
use serde::{Deserialize, Serialize};
use trail_base::{ContinuousRuntimeClock, OwnedTask, SharedClock, TrailResult, monotonic_deadline};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Android, "device.location");

pub struct AndroidMockLocation;

impl AndroidMockLocation {
    pub const PROVIDERS: [&'static str; 3] = ["gps", "network", "fused"];
    pub const APP_OP_PACKAGE: &'static str = "com.android.shell";
    pub const APP_OP: &'static str = "android:mock_location";
    pub const APP_OP_MARKER: &'static str = "@@trail-appop";
    pub const READ_APP_OP_SCRIPT: &'static str = "appops get com.android.shell android:mock_location";

    /// Horizontal accuracy, in meters, of the simulated fix. Without it Android reports 100 m, and
    /// the Google Play Services fused provider (what Google Maps uses) then prefers any real fix
    /// that is more accurate (a Wi‑Fi/cell fix is ~25 m): the dot flickers between the two places.
    /// 1 m beats every real source, so the simulated place wins.
    pub const ACCURACY_METERS: u32 = 1;

    /// `MOCK_LOCATION: allow; time=+1m2s ago` -> `allow`; `No operations.` -> `default`.
    pub fn parse_app_op_mode(output: &str) -> Option<String> {
        if let Some((_, rest)) = output.split_once("MOCK_LOCATION:") {
            let mode: String =
                rest.trim_start_matches([' ', '\t']).chars().take_while(|c| *c != ';' && !c.is_whitespace()).collect();
            return (!mode.is_empty()).then_some(mode);
        }
        output.contains("No operations.").then(|| "default".to_owned())
    }

    pub fn enable_script(latitude: f64, longitude: f64) -> String {
        let mut lines = vec![format!("appops set {} {} allow", Self::APP_OP_PACKAGE, Self::APP_OP)];
        for provider in Self::PROVIDERS {
            lines.push(format!(
                "cmd location providers add-test-provider {provider}; echo @@trail-rc-add-{provider}=$?"
            ));
            lines.push(format!("cmd location providers set-test-provider-enabled {provider} true"));
            lines.push(Self::set_location_line(provider, latitude, longitude));
        }
        lines.push(format!("echo {}", Self::APP_OP_MARKER));
        lines.push(Self::READ_APP_OP_SCRIPT.to_owned());
        lines.join("\n")
    }

    pub fn feed_script(latitude: f64, longitude: f64) -> String {
        Self::PROVIDERS.map(|provider| Self::set_location_line(provider, latitude, longitude)).join("\n")
    }

    pub fn restore_script(restore: &AndroidMockLocationRestore) -> String {
        let mut lines: Vec<String> = restore
            .providers
            .iter()
            .map(|provider| format!("cmd location providers remove-test-provider {provider}"))
            .collect();
        lines.push(format!("appops set {} {} {}", Self::APP_OP_PACKAGE, Self::APP_OP, restore.app_op_mode));
        lines.push(format!("echo {}", Self::APP_OP_MARKER));
        lines.push(Self::READ_APP_OP_SCRIPT.to_owned());
        lines.join("\n")
    }

    pub fn parse_enable(output: &str) -> AndroidMockLocationEnableResult {
        let mut parts = output.split(Self::APP_OP_MARKER);
        let commands = parts.next().unwrap_or("");
        AndroidMockLocationEnableResult {
            added_providers: successful_providers("add", commands),
            fed_providers: successful_providers("set", commands),
            app_op_mode: parts.next().and_then(Self::parse_app_op_mode),
        }
    }

    /// Dot decimal always, whatever the computer's locale.
    pub fn coordinate(value: f64) -> String {
        format!("{value:.7}")
    }

    fn set_location_line(provider: &str, latitude: f64, longitude: f64) -> String {
        format!(
            "cmd location providers set-test-provider-location {provider} --location {},{} --accuracy {}; \
             echo @@trail-rc-set-{provider}=$?",
            Self::coordinate(latitude),
            Self::coordinate(longitude),
            Self::ACCURACY_METERS
        )
    }
}

fn successful_providers(operation: &str, output: &str) -> Vec<String> {
    AndroidMockLocation::PROVIDERS
        .iter()
        .filter(|provider| {
            let receipt = format!("@@trail-rc-{operation}-{provider}=0");
            output.split(['\n', '\r']).any(|line| line == receipt)
        })
        .map(|provider| (*provider).to_owned())
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidMockLocationEnableResult {
    /// rc 0 on `add-test-provider`.
    pub added_providers: Vec<String>,
    /// rc 0 on `set-test-provider-location`.
    pub fed_providers: Vec<String>,
    /// Read at the end of the script.
    pub app_op_mode: Option<String>,
}

/// What the device had before Trail simulated its location. The restore ledger keeps it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AndroidMockLocationRestore {
    /// "allow" | "ignore" | "deny" | "default" | "foreground" ..., as read.
    pub app_op_mode: String,
    /// The providers Trail added.
    pub providers: Vec<String>,
}

/// Runs a script in the device's shell and returns what it printed.
pub type AndroidLocationShell = Arc<dyn Fn(String) -> BoxFuture<'static, TrailResult<String>> + Send + Sync>;

#[derive(Default)]
struct FeedState {
    latitude: f64,
    longitude: f64,
    task: Option<OwnedTask<()>>,
    /// Which start the running task belongs to, so a loop that gives up never clears a newer one.
    run: u64,
}

/// Re-feeds the test providers so the simulated position stays fresh. Coordinates are device
/// location data: never logged.
pub struct AndroidMockLocationFeeder {
    shell: AndroidLocationShell,
    interval_nanoseconds: u64,
    clock: SharedClock,
    state: Arc<Mutex<FeedState>>,
}

fn locked(state: &Mutex<FeedState>) -> MutexGuard<'_, FeedState> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl AndroidMockLocationFeeder {
    /// 1 s: the conservative interval, until it is measured how long Maps keeps a position unfed.
    pub const STANDARD_INTERVAL_NANOSECONDS: u64 = 1_000_000_000;
    pub const MAX_CONSECUTIVE_FAILURES: u32 = 3;

    pub fn new(shell: AndroidLocationShell) -> Self {
        Self::with_timing(shell, Self::STANDARD_INTERVAL_NANOSECONDS, ContinuousRuntimeClock::shared())
    }

    pub fn with_timing(shell: AndroidLocationShell, interval_nanoseconds: u64, clock: SharedClock) -> Self {
        Self { shell, interval_nanoseconds, clock, state: Arc::default() }
    }

    pub fn is_running(&self) -> bool {
        locked(&self.state).task.is_some()
    }

    /// Idempotent: when already running, only the coordinates change.
    pub fn start(&self, latitude: f64, longitude: f64) {
        let mut state = locked(&self.state);
        state.latitude = latitude;
        state.longitude = longitude;
        if state.task.is_some() {
            return;
        }
        state.run += 1;
        state.task = Some(OwnedTask::spawn(run(
            Arc::clone(&self.shell),
            self.interval_nanoseconds,
            Arc::clone(&self.clock),
            Arc::clone(&self.state),
            state.run,
        )));
    }

    pub fn update(&self, latitude: f64, longitude: f64) {
        let mut state = locked(&self.state);
        state.latitude = latitude;
        state.longitude = longitude;
    }

    /// Cancels and waits for the loop to end.
    pub async fn stop(&self) {
        let task = locked(&self.state).task.take();
        if let Some(task) = task {
            task.cancel();
            task.value().await;
        }
    }
}

async fn run(
    shell: AndroidLocationShell,
    interval_nanoseconds: u64,
    clock: SharedClock,
    state: Arc<Mutex<FeedState>>,
    this_run: u64,
) {
    let mut failures = 0;
    loop {
        clock.sleep_until(monotonic_deadline(std::time::Duration::from_nanos(interval_nanoseconds), clock.now())).await;
        let script = {
            let state = locked(&state);
            AndroidMockLocation::feed_script(state.latitude, state.longitude)
        };
        // adb can exit successfully because the script ends with echo. Check the command receipts
        // to detect when Android stopped accepting the mock fix.
        let failure = match shell(script).await {
            Ok(output) if successful_providers("set", &output).iter().any(|provider| provider == "gps") => None,
            Ok(_) => Some(("error.type", LogValue::public("gps_provider_rejected"))),
            Err(error) => Some(("error", LogValue::error(&error))),
        };
        let Some(failure) = failure else {
            failures = 0;
            continue;
        };
        failures += 1;
        LOG.debug("mock location feed failed", &[failure]);
        if failures >= AndroidMockLocationFeeder::MAX_CONSECUTIVE_FAILURES {
            LOG.debug("mock location feed stopped after repeated failures", &[]);
            let mut state = locked(&state);
            if state.run == this_run {
                state.task = None;
            }
            return;
        }
    }
}
