use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_base::TrailErrorDetail;
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{PerformanceSample, PerformanceTargetSource};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct PerformanceCommand;

impl PerformanceCommand {
    pub fn command() -> Command {
        Command::new("performance")
            .about("Inspect lightweight process performance.")
            .subcommand(PerformanceSampleCommand::command())
    }
}

arguments! {
    pub struct PerformanceSampleCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Bundle identifier to resolve when no PID is supplied."),
        pid: Option<i64> = Arg::option().help("Positive process ID. Overrides app and foreground targeting."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl PerformanceSampleCommand {
    pub fn command() -> Command {
        Command::new("sample").about("Capture one CPU and resident-memory sample.").parses::<Self>()
    }
}

fn performance_description(sample: &PerformanceSample) -> String {
    let unavailable = || "unavailable".to_owned();
    let cpu = sample.metrics.cpu_percent.map_or_else(unavailable, |cpu| format!("{cpu:.1}%"));
    let memory = sample
        .metrics
        .resident_memory_bytes
        .map_or_else(unavailable, |bytes| format!("{:.1} MiB ({bytes} bytes)", bytes as f64 / 1_048_576.0));
    let target = match (sample.selected_process_id, sample.target_source, sample.application_id.as_ref()) {
        (Some(pid), _, _) => pid.to_string(),
        (None, PerformanceTargetSource::Application, Some(app)) => app.clone(),
        _ => "unresolved".to_owned(),
    };
    let mut lines = vec![
        format!("Target: {target} ({})", sample.target_source.as_str()),
        format!("Application: {}", sample.application_id.as_deref().unwrap_or("-")),
        format!("CPU: {cpu}"),
        format!("Resident memory: {memory}"),
        format!("Captured at: {}", sample.captured_at),
    ];
    if let Some(note) = &sample.note {
        lines.push(format!("Note: {note}"));
    }
    lines.join("\n")
}

#[async_trait]
impl TrailRun for PerformanceSampleCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            if self.pid.is_some_and(|pid| pid <= 0) {
                let mut error = TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "A performance process ID must be positive.",
                );
                error.details = vec![TrailErrorDetail::new("field", "pid")];
                return Err(error.into());
            }
            let selected = select_device(self.device.as_deref(), environment)?;
            let sample = environment.sample_performance(&selected, self.app.as_deref(), self.pid).await?;
            output.success("performance.sample", &sample, self.json, &performance_description(&sample))
        }
        .await;
        output.finish("performance.sample", self.json, outcome)
    }
}
