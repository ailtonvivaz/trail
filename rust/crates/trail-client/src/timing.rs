//! Where the time of one client process went, by phase.
//!
//! Off unless `TRAIL_TIMING` is set or a surface turns it on (`trail --timing`): a disabled collector
//! costs one atomic load per phase and records nothing. It is a measuring instrument: nothing reads it
//! to decide what to do. A phase can run more than once in a process (a 401 repeats `ensure`), so a
//! row is a total and a count, in the order the phase first ran.

use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Format {
    /// One aligned row per phase, for a person.
    Table,
    /// One JSON object on one line, for a harness.
    Json,
}

impl Format {
    /// `1`, `true` and `table` are the table; `json` is one JSON line. Anything else is off.
    pub fn named(value: &str) -> Option<Self> {
        match value.to_lowercase().as_str() {
            "1" | "true" | "table" => Some(Self::Table),
            "json" => Some(Self::Json),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Phase {
    pub count: u64,
    #[serde(rename = "maximumNanoseconds")]
    pub maximum_nanoseconds: u64,
    pub name: String,
    #[serde(rename = "totalNanoseconds")]
    pub total_nanoseconds: u64,
}

impl Phase {
    pub fn total_milliseconds(&self) -> f64 {
        self.total_nanoseconds as f64 / 1_000_000.0
    }
}

/// Phase names. A surface may add its own; these are the ones the client records.
pub mod phase_name {
    /// The lifecycle's `ensure` as a whole: registry, identity, health, and a start if needed.
    pub const ENSURE: &str = "ensure";
    /// Registry and credential files plus the daemon process identity check.
    pub const REGISTRY: &str = "ensure.registry";
    /// The `GET /health` round trip inside `ensure`.
    pub const HEALTH: &str = "ensure.health";
    /// Building the authorised wire client for the endpoint.
    pub const MAKE_CLIENT: &str = "makeClient";
    /// The operation itself, from the first byte sent to the decoded result.
    pub const OPERATION: &str = "operation";
}

#[derive(Default)]
struct State {
    format: Option<Format>,
    phases: Vec<Phase>,
    process_start_to_main_nanoseconds: Option<u64>,
}

pub struct TrailClientTiming {
    enabled: AtomicBool,
    state: Mutex<State>,
}

impl TrailClientTiming {
    pub fn new(format: Option<Format>) -> Self {
        Self {
            enabled: AtomicBool::new(format.is_some()),
            state: Mutex::new(State { format, ..State::default() }),
        }
    }

    /// The process-wide collector the client reports to.
    pub fn shared() -> &'static Self {
        static SHARED: OnceLock<TrailClientTiming> = OnceLock::new();
        SHARED.get_or_init(|| Self::new(std::env::var("TRAIL_TIMING").ok().and_then(|value| Format::named(&value))))
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.load(Ordering::Relaxed)
    }

    pub fn format(&self) -> Option<Format> {
        self.state().format
    }

    /// Turns the collector on for the rest of the process.
    pub fn enable(&self, format: Format) {
        self.state().format = Some(format);
        self.enabled.store(true, Ordering::Relaxed);
    }

    pub fn record(&self, name: &str, nanoseconds: u64) {
        if !self.is_enabled() {
            return;
        }
        let mut state = self.state();
        let index = state.phases.iter().position(|phase| phase.name == name).unwrap_or_else(|| {
            state.phases.push(Phase { count: 0, maximum_nanoseconds: 0, name: name.to_owned(), total_nanoseconds: 0 });
            state.phases.len() - 1
        });
        let phase = &mut state.phases[index];
        phase.count += 1;
        phase.total_nanoseconds = phase.total_nanoseconds.saturating_add(nanoseconds);
        phase.maximum_nanoseconds = phase.maximum_nanoseconds.max(nanoseconds);
    }

    /// Records one pass of a phase that began at `start`, for code with early exits.
    pub fn record_since(&self, name: &str, start: Instant) {
        if self.is_enabled() {
            self.record(name, u64::try_from(start.elapsed().as_nanos()).unwrap_or(u64::MAX));
        }
    }

    /// Runs `body` as one pass of the phase. The time is recorded whether it succeeds or fails.
    pub async fn measure<F: Future>(&self, name: &str, body: F) -> F::Output {
        if !self.is_enabled() {
            return body.await;
        }
        let start = Instant::now();
        let value = body.await;
        self.record_since(name, start);
        value
    }

    /// The synchronous twin of `measure`.
    pub fn measure_synchronously<T>(&self, name: &str, body: impl FnOnce() -> T) -> T {
        if !self.is_enabled() {
            return body();
        }
        let start = Instant::now();
        let value = body();
        self.record_since(name, start);
        value
    }

    /// Called first thing in `main`: how long the process took to get there.
    pub fn mark_main_entered(&self) {
        if self.is_enabled() {
            let elapsed = nanoseconds_since_process_start();
            self.state().process_start_to_main_nanoseconds = elapsed;
        }
    }

    pub fn phases(&self) -> Vec<Phase> {
        self.state().phases.clone()
    }

    /// The report in the collector's format, or `None` when it is off.
    pub fn rendered_report(&self) -> Option<String> {
        let (format, phases, to_main) = {
            let state = self.state();
            (state.format?, state.phases.clone(), state.process_start_to_main_nanoseconds)
        };
        let total = nanoseconds_since_process_start();
        Some(match format {
            Format::Json => {
                // Keys sorted, so a harness reads a stable line.
                let mut body = serde_json::Map::new();
                body.insert("phases".into(), serde_json::json!(phases));
                if let Some(to_main) = to_main {
                    body.insert("processStartToMainNanoseconds".into(), to_main.into());
                }
                if let Some(total) = total {
                    body.insert("processTotalNanoseconds".into(), total.into());
                }
                serde_json::json!({ "timing": body }).to_string()
            }
            Format::Table => table(&phases, to_main, total),
        })
    }
}

fn table(phases: &[Phase], to_main: Option<u64>, total: Option<u64>) -> String {
    let milliseconds = |nanoseconds: u64| format!("{:.1}", nanoseconds as f64 / 1_000_000.0);
    let mut rows = Vec::new();
    if let Some(to_main) = to_main {
        rows.push(("process start → main".to_owned(), milliseconds(to_main), String::new()));
    }
    for phase in phases {
        let count = if phase.count > 1 { format!("×{}", phase.count) } else { String::new() };
        rows.push((phase.name.clone(), milliseconds(phase.total_nanoseconds), count));
    }
    if let Some(total) = total {
        rows.push(("process total".to_owned(), milliseconds(total), String::new()));
    }
    let name_width = rows.iter().map(|row| row.0.chars().count()).max().unwrap_or(0);
    let value_width = rows.iter().map(|row| row.1.len()).max().unwrap_or(0);
    rows.iter()
        .map(|(name, value, count)| {
            let line = format!("{name:<name_width$}  {value:>value_width$} ms");
            if count.is_empty() { line } else { format!("{line}  {count}") }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// Wall time since the kernel started this process, or `None` where the host does not say.
fn nanoseconds_since_process_start() -> Option<u64> {
    let identity = trail_host::identity::current_process_start_identity()?;
    let mut parts = identity.strip_prefix("darwin:")?.split(':').skip(1);
    let seconds: u64 = parts.next()?.parse().ok()?;
    let microseconds: u64 = parts.next()?.parse().ok()?;
    let started = u128::from(seconds) * 1_000_000 + u128::from(microseconds);
    let now = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_micros();
    u64::try_from(now.saturating_sub(started) * 1_000).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn names(timing: &TrailClientTiming) -> Vec<String> {
        timing.phases().into_iter().map(|phase| phase.name).collect()
    }

    #[tokio::test]
    async fn a_disabled_collector_records_nothing_and_still_runs_the_work() {
        let timing = TrailClientTiming::new(None);
        assert_eq!(timing.measure("ensure", async { 3 }).await, 3);
        timing.record("operation", 5);
        assert!(!timing.is_enabled());
        assert!(timing.phases().is_empty());
        assert_eq!(timing.rendered_report(), None);
    }

    #[test]
    fn a_phase_that_runs_twice_is_one_row_with_a_count_in_first_run_order() {
        let timing = TrailClientTiming::new(Some(Format::Table));
        timing.record("ensure", 2_000_000);
        timing.record("operation", 10_000_000);
        timing.record("ensure", 3_000_000);

        assert_eq!(names(&timing), ["ensure", "operation"]);
        let first = &timing.phases()[0];
        assert_eq!((first.count, first.total_nanoseconds, first.maximum_nanoseconds), (2, 5_000_000, 3_000_000));
    }

    #[tokio::test]
    async fn a_phase_that_fails_is_still_timed_and_the_error_reaches_the_caller() {
        let timing = TrailClientTiming::new(Some(Format::Json));
        let refused: Result<(), &str> = timing.measure("operation", async { Err("refused") }).await;
        assert_eq!(refused, Err("refused"));
        assert_eq!(names(&timing), ["operation"]);
    }

    #[test]
    fn turning_the_collector_on_later_starts_recording_from_there() {
        let timing = TrailClientTiming::new(None);
        timing.record("before", 1);
        timing.enable(Format::Json);
        timing.record("after", 1);
        assert_eq!(names(&timing), ["after"]);
        assert_eq!(timing.format(), Some(Format::Json));
    }

    #[test]
    fn the_json_report_is_one_line_a_harness_can_decode() {
        let timing = TrailClientTiming::new(Some(Format::Json));
        timing.record("ensure", 4_200_000);
        let rendered = timing.rendered_report().unwrap();
        assert!(!rendered.contains('\n'));
        let report: serde_json::Value = serde_json::from_str(&rendered).unwrap();
        let phase = &report["timing"]["phases"][0];
        assert_eq!(phase["name"], "ensure");
        assert_eq!(phase["totalNanoseconds"], 4_200_000);
    }

    #[test]
    fn the_table_shows_milliseconds_and_marks_a_repeated_phase() {
        let phase = |name: &str, count, total| Phase {
            count,
            maximum_nanoseconds: total,
            name: name.to_owned(),
            total_nanoseconds: total,
        };
        let phases = [phase("ensure", 2, 9_500_000), phase("operation", 1, 41_250_000)];
        let rendered = table(&phases, Some(12_300_000), Some(80_000_000));
        let lines: Vec<&str> = rendered.lines().collect();
        assert_eq!(lines.len(), 4);
        assert!(lines[0].starts_with("process start → main") && lines[0].ends_with("12.3 ms"));
        assert!(lines[1].ends_with("9.5 ms  ×2"));
        assert!(lines[2].ends_with("41.2 ms") || lines[2].ends_with("41.3 ms"));
        assert!(lines[3].ends_with("80.0 ms"));
    }

    #[test]
    fn timing_format_values() {
        for (value, expected) in [
            ("1", Format::Table),
            ("true", Format::Table),
            ("table", Format::Table),
            ("json", Format::Json),
            ("JSON", Format::Json),
        ] {
            assert_eq!(Format::named(value), Some(expected), "{value}");
        }
        for off in ["0", "", "yes"] {
            assert_eq!(Format::named(off), None);
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_host_tells_how_long_this_process_has_been_alive() {
        assert!(nanoseconds_since_process_start().unwrap() > 0);
    }
}
