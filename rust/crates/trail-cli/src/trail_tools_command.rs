use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client_models::{ToolCapabilityAvailability, ToolCapabilityReport};

use crate::environment::CommandEnvironment;
use crate::*;

arguments! {
    pub struct ToolsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ToolsCommand {
    pub fn command() -> Command {
        Command::new("tools").about("List Tool capabilities available for one device.").parses::<Self>()
    }
}

fn capability_line(capability: &ToolCapabilityAvailability) -> String {
    let mut operations: Vec<_> = capability.operations.iter().collect();
    operations.sort_by(|left, right| left.operation_id.cmp(&right.operation_id));
    let operations = if operations.is_empty() {
        "no operations".to_owned()
    } else {
        operations
            .iter()
            .map(|operation| format!("{}={}", operation.operation_id, operation.status.as_str()))
            .collect::<Vec<_>>()
            .join(",")
    };
    format!("{}\t{}\t{operations}", capability.capability_id.as_str(), capability.status.as_str())
}

fn capabilities_text(report: &ToolCapabilityReport) -> String {
    if report.capabilities.is_empty() {
        return "No Tool capabilities reported.".to_owned();
    }
    let mut capabilities: Vec<_> = report.capabilities.iter().collect();
    capabilities.sort_by_key(|capability| capability.capability_id.as_str());
    capabilities.into_iter().map(capability_line).collect::<Vec<_>>().join("\n")
}

#[async_trait]
impl TrailRun for ToolsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "tools";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let report = environment.tool_capabilities(&selected).await?;
            let diagnostics: Vec<_> =
                report.capabilities.iter().filter_map(|capability| capability.diagnostic.clone()).collect();
            output.diagnostics(&diagnostics);
            output.success(COMMAND, &report, self.json, &capabilities_text(&report))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
