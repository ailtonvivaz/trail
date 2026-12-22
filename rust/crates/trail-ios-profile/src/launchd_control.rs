use std::collections::{BTreeSet, HashSet};
use std::future::Future;
use std::sync::Arc;
use std::time::{Duration, Instant};

use futures_util::stream::{self, StreamExt};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{
    LOG, SharedCommandExecutor, SimulatorCommand, SimulatorCommandResult, SimulatorCommandTermination,
};
use trail_logging::LogValue;

use crate::RuntimeLaunchdJob;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SimulatorLaunchdFailure {
    pub target: String,
    pub reason: String,
}

/// What one batch of `launchctl` work achieved: a target that failed is named.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct SimulatorLaunchdOutcome {
    pub succeeded: Vec<String>,
    pub failures: Vec<SimulatorLaunchdFailure>,
    pub elapsed: Duration,
    /// How many times Trail crossed into the guest for this batch. One is the goal; the per-target
    /// fallback pays one per target.
    pub guest_call_count: usize,
}

impl SimulatorLaunchdOutcome {
    pub fn is_complete(&self) -> bool {
        self.failures.is_empty()
    }
}

/// `launchctl` inside one booted Simulator, the only way to change a running `launchd_sim`.
///
/// Every call crosses the host to guest bridge through `simctl spawn`, so the shape of a batch
/// matters more than what it does. Only `bootstrap` batches: it takes a domain and a list of job
/// paths, and loads them all in one crossing (measured: 3 jobs in 0.34 s). `bootout` and `enable`
/// take a single service target (given several, `launchctl` applies the first and returns success
/// for the lot), so those run one call per label in a bounded pool (measured: 126 labels booted
/// out in 10.0 s with eight in flight).
#[derive(Clone)]
pub struct SimulatorLaunchdControl {
    pub udid: String,
    xcrun_path: String,
    command_executor: SharedCommandExecutor,
    call_timeout: Duration,
    parallelism: usize,
}

impl SimulatorLaunchdControl {
    pub const DEFAULT_PARALLELISM: usize = 8;
    pub const DEFAULT_CALL_TIMEOUT: Duration = Duration::from_secs(30);

    pub fn new(udid: impl Into<String>, command_executor: SharedCommandExecutor) -> Self {
        Self {
            udid: udid.into(),
            xcrun_path: "/usr/bin/xcrun".to_owned(),
            command_executor,
            call_timeout: Self::DEFAULT_CALL_TIMEOUT,
            parallelism: Self::DEFAULT_PARALLELISM,
        }
    }

    #[must_use]
    pub fn xcrun_path(mut self, path: impl Into<String>) -> Self {
        self.xcrun_path = path.into();
        self
    }

    #[must_use]
    pub fn call_timeout(mut self, timeout: Duration) -> Self {
        self.call_timeout = timeout;
        self
    }

    #[must_use]
    pub fn parallelism(mut self, parallelism: usize) -> Self {
        self.parallelism = parallelism.max(1);
        self
    }

    // The runtime's own view.

    /// Labels the guest's `launchd_sim` reports as disabled, from its override store in memory.
    pub async fn disabled_labels(&self) -> TrailResult<BTreeSet<String>> {
        let output = self.query(&["launchctl", "print-disabled", "system"], "launchctl print-disabled system").await?;
        Ok(Self::parse_disabled(&output))
    }

    /// Labels of jobs that have a PID right now.
    pub async fn running_labels(&self) -> TrailResult<BTreeSet<String>> {
        Ok(Self::parse_running(&self.list().await?))
    }

    /// Host pids of the running jobs among `labels`. The guest's jobs are host processes
    /// (`launchd_sim` spawns them), so the pid `launchctl list` prints is the host's.
    pub async fn running_process_ids(&self, labels: &BTreeSet<String>) -> TrailResult<HashSet<i32>> {
        Ok(Self::parse_process_ids(&self.list().await?, labels))
    }

    /// Labels of every job loaded right now, running or not.
    pub async fn loaded_labels(&self) -> TrailResult<BTreeSet<String>> {
        Ok(Self::parse_loaded(&self.list().await?))
    }

    pub(crate) fn parse_process_ids(output: &str, labels: &BTreeSet<String>) -> HashSet<i32> {
        rows(output)
            .filter(|[_, _, label]| labels.contains(*label))
            .filter_map(|[pid, ..]| pid.parse::<i32>().ok())
            .filter(|pid| *pid > 0)
            .collect()
    }

    pub(crate) fn parse_loaded(output: &str) -> BTreeSet<String> {
        rows(output).map(|[.., label]| label.to_owned()).collect()
    }

    /// `"label" => disabled` (or `=> true`) lines of `launchctl print-disabled system`.
    pub(crate) fn parse_disabled(output: &str) -> BTreeSet<String> {
        output
            .split('\n')
            .filter(|line| line.contains("=> disabled") || line.contains("=> true"))
            .filter_map(|line| line.split('"').filter(|piece| !piece.is_empty()).nth(1))
            .map(str::to_owned)
            .collect()
    }

    /// `PID\tStatus\tLabel` rows of `launchctl list`; a row without a PID is a job that is loaded
    /// but not running, which is exactly what a disabled job should look like.
    pub(crate) fn parse_running(output: &str) -> BTreeSet<String> {
        rows(output).filter(|[pid, ..]| pid.parse::<i64>().is_ok()).map(|[.., label]| label.to_owned()).collect()
    }

    // Changing a running guest.

    /// Unloads jobs without touching the override store, which is what keeps a live slim
    /// ephemeral: nothing is written, and the next boot of the device is a normal one.
    ///
    /// One crossing per label, bounded by the parallelism. A label whose job was already unloaded
    /// comes back as a failure with `No such process`, which the caller reads as nothing to do.
    pub async fn bootout(&self, labels: &[String]) -> SimulatorLaunchdOutcome {
        self.each_label("bootout", labels).await
    }

    /// Loads jobs back into the running guest: one crossing for the whole list.
    ///
    /// The paths are the runtime's own, inside the mounted RuntimeRoot. A guest-shaped
    /// `/System/Library/…` path would resolve against the host and load macOS's job of that name
    /// into the Simulator, which `RuntimeLaunchdInventory` is what keeps from happening.
    pub async fn bootstrap(&self, jobs: &[RuntimeLaunchdJob]) -> SimulatorLaunchdOutcome {
        if jobs.is_empty() {
            return SimulatorLaunchdOutcome::default();
        }
        let started = Instant::now();
        let mut arguments = vec!["launchctl", "bootstrap", "system"];
        arguments.extend(jobs.iter().map(|job| job.plist_path.as_str()));
        let stderr = match self.spawn(&arguments).await {
            Ok(batch) if batch.termination.succeeded() => {
                let mut succeeded: Vec<String> = jobs.iter().map(|job| job.label.clone()).collect();
                succeeded.sort();
                return SimulatorLaunchdOutcome {
                    succeeded,
                    failures: Vec::new(),
                    elapsed: started.elapsed(),
                    guest_call_count: 1,
                };
            }
            Ok(batch) => batch.standard_error,
            Err(error) => {
                LOG.debug(
                    "The batched launchctl bootstrap did not run",
                    &[("udid", LogValue::id(&self.udid)), ("cause", LogValue::error(&error))],
                );
                "unavailable".to_owned()
            }
        };
        LOG.debug(
            "Batched launchctl bootstrap was refused; falling back to one call per job",
            &[("udid", LogValue::id(&self.udid)), ("stderr", LogValue::private(stderr))],
        );

        let calls = jobs.iter().map(|job| {
            (job.label.clone(), self.spawn(&["launchctl", "bootstrap", "system", &job.plist_path]))
        });
        let mut outcome = self.pool(calls.collect()).await;
        outcome.elapsed = started.elapsed();
        outcome.guest_call_count += 1;
        outcome
    }

    /// Clears the disabled bit of each label in the running `launchd_sim`.
    ///
    /// This is the undo of a slim boot: the jobs stay unloaded for this session, and the store
    /// `launchd_sim` rewrites at shutdown has nothing of Trail's left in it. One label per call:
    /// `launchctl enable` applies only the first of several targets.
    pub async fn enable(&self, labels: &[String]) -> SimulatorLaunchdOutcome {
        self.each_label("enable", labels).await
    }

    // Plumbing.

    async fn each_label(&self, verb: &str, labels: &[String]) -> SimulatorLaunchdOutcome {
        if labels.is_empty() {
            return SimulatorLaunchdOutcome::default();
        }
        let started = Instant::now();
        let calls = labels
            .iter()
            .map(|label| (label.clone(), self.spawn(&["launchctl", verb, &format!("system/{label}")])));
        let mut outcome = self.pool(calls.collect()).await;
        outcome.elapsed = started.elapsed();
        outcome
    }

    /// Runs the calls with at most `parallelism` crossings in flight.
    async fn pool<F>(&self, calls: Vec<(String, F)>) -> SimulatorLaunchdOutcome
    where
        F: Future<Output = TrailResult<SimulatorCommandResult>> + Send,
    {
        let mut results = stream::iter(calls.into_iter().map(|(name, call)| async move { (name, call.await) }))
            .buffer_unordered(self.parallelism);
        let mut outcome = SimulatorLaunchdOutcome::default();
        while let Some((target, result)) = results.next().await {
            outcome.guest_call_count += 1;
            match result {
                Ok(command) if command.termination.succeeded() => outcome.succeeded.push(target),
                Ok(command) => outcome.failures.push(SimulatorLaunchdFailure { target, reason: reason(&command) }),
                Err(error) => outcome.failures.push(SimulatorLaunchdFailure { target, reason: error.to_string() }),
            }
        }
        outcome.succeeded.sort();
        outcome.failures.sort_by(|a, b| a.target.cmp(&b.target));
        outcome
    }

    fn spawn(
        &self,
        arguments: &[&str],
    ) -> impl Future<Output = TrailResult<SimulatorCommandResult>> + Send + use<> {
        let executor = Arc::clone(&self.command_executor);
        let command = SimulatorCommand::new(
            self.xcrun_path.clone(),
            ["simctl", "spawn", self.udid.as_str()].iter().chain(arguments).copied(),
        );
        let timeout = self.call_timeout;
        async move { executor.run(command, timeout).await }
    }

    async fn list(&self) -> TrailResult<String> {
        self.query(&["launchctl", "list"], "launchctl list").await
    }

    async fn query(&self, arguments: &[&str], name: &str) -> TrailResult<String> {
        let result = self.spawn(arguments).await?;
        if result.termination.succeeded() {
            return Ok(result.standard_output);
        }
        Err(TrailError::new(TrailErrorCode::DeviceNotReady, "A launchctl command failed inside the iOS Simulator.")
            .retryable(true)
            .detail("udid", self.udid.clone())
            .detail("command", name)
            .detail("reason", reason(&result)))
    }
}

/// The three-column rows under the header of `launchctl list`.
fn rows(output: &str) -> impl Iterator<Item = [&str; 3]> {
    output.split('\n').filter(|line| !line.is_empty()).skip(1).filter_map(|line| {
        let fields: Vec<&str> = line.split('\t').filter(|field| !field.is_empty()).collect();
        <[&str; 3]>::try_from(fields).ok()
    })
}

fn reason(result: &SimulatorCommandResult) -> String {
    let text =
        if result.standard_error.is_empty() { &result.standard_output } else { &result.standard_error };
    let trimmed = text.trim();
    if !trimmed.is_empty() {
        return trimmed.chars().take(200).collect();
    }
    match result.termination {
        SimulatorCommandTermination::Exited(code) => format!("exited {code}"),
        SimulatorCommandTermination::Signaled(signal) => format!("signaled {signal}"),
    }
}
