use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_mcp::skill;

use crate::environment::CommandEnvironment;
use crate::*;

arguments! {
    /// Prints the Trail skill: `SKILL.md`, or one of its references. The MCP server serves the same
    /// files as resources and `trail integrations install-skill` writes them to disk.
    pub struct GuideCommand {
        topic: Option<String> = Arg::argument().help("Topic to print; omit for the skill itself."),
    }
}

impl GuideCommand {
    pub fn command() -> Command {
        Command::new("guide")
            .about("Read how to drive Trail: the skill, or one topic (recovery, workflow, accessibility, accessibility-audit, accessibility-reader, accessibility-rotor, accessibility-semantics, accessibility-settings, accessibility-speech, accessibility-tree, debugging, debugging-crash, debugging-state, debugging-traffic, evidence, evidence-report, evidence-video, scenarios, scenarios-authoring, scenarios-diagnosis, scenarios-example, simulation, simulation-device, simulation-location, simulation-media, simulation-network, simulation-permissions, simulation-regional, testing, testing-journeys, testing-waits, commands).")
            .discussion("`trail help <topic>` prints the same topic.")
            .parses::<Self>()
    }
}

#[async_trait]
impl TrailRun for GuideCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let Some(markdown) = skill::markdown(self.topic.as_deref()) else {
            return Err(CommandFailure::Usage(format!(
                "Unknown topic '{}'. Topics: {}.",
                self.topic.as_deref().unwrap_or_default(),
                skill::topics().join(", ")
            )));
        };
        let terminator = if markdown.ends_with('\n') { "" } else { "\n" };
        environment.write_standard_output(&format!("{markdown}{terminator}"));
        Ok(())
    }
}
