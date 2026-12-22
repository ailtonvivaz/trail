//! The guides shipped with the skill against the command line that serves them, and the identity of
//! the MCP server.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, parsed, run};
use trail_api as api;
use trail_cli::TrailCommand;
use trail_cli::environment::DaemonEnvironment;
use trail_client::{ClientIdentityDetector, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    ActionReceipt, ApplicationTarget, ElementInputAction, ElementQuery, ElementQuerySource, InputAction,
    InputCompletionPolicy,
};

#[derive(Default)]
struct Fake {
    harness: Harness,
    action: Mutex<Option<InputAction>>,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn perform_input(
        &self,
        _device_id: &str,
        action: InputAction,
        _completion: InputCompletionPolicy,
        _scroll_into_view: bool,
        _expect_screen_reader: Option<api::ScreenReaderExpectation>,
    ) -> TrailClientResult<ActionReceipt> {
        *locked(&self.action) = Some(action);
        Err(TrailClientError::new(TrailClientErrorCode::Internal, "Only the action is read."))
    }
}

#[test]
fn the_cli_parses_the_examples_shipped_in_the_guides() {
    for file in trail_mcp::skill::files() {
        if file.path == "references/commands.md" {
            continue;
        }
        // Inline code spans that stay on one line, then the lines of code blocks.
        let inline = file
            .markdown
            .lines()
            .flat_map(|line| line.split('`').skip(1).step_by(2))
            .filter(|span| span.starts_with("trail "));
        let blocks = file.markdown.lines().filter(|line| line.starts_with("trail "));
        for command in inline.chain(blocks) {
            let arguments: Vec<&str> = command.split(' ').filter(|part| !part.is_empty()).skip(1).collect();
            if let Err(exit) = parsed(&arguments) {
                panic!("{}: {command}: {}{}", file.path, exit.stdout, exit.stderr);
            }
        }
    }
}

#[tokio::test]
async fn a_printed_element_reference_names_the_element_and_plain_text_stays_a_value() {
    let tapped = |source: ElementQuerySource| {
        InputAction::Element(ElementInputAction::Tap {
            application: ApplicationTarget::Foreground,
            query: ElementQuery::new(source).unwrap(),
        })
    };
    for (value, source) in [
        ("@e12", ElementQuerySource { element_id: Some("e12".to_owned()), ..Default::default() }),
        ("e12", ElementQuerySource { value: Some("e12".to_owned()), ..Default::default() }),
    ] {
        let fake = Fake::default();
        assert_ne!(run(&fake, &["tap", value, "--device", "ios:one"]).await, 0);
        assert_eq!(*locked(&fake.action), Some(tapped(source)), "{value}");
    }
}

#[test]
fn every_cli_command_the_skill_names_is_a_trail_subcommand() {
    let dump = trail_args::parse(
        &TrailCommand::command(),
        &["--experimental-dump-help".to_owned()],
        &trail_args::Context { columns: 80, shell: None },
    );
    let Err(exit) = dump else { panic!("the dump request ran a command") };
    let dump: serde_json::Value = serde_json::from_str(&exit.stdout).unwrap();
    let subcommands: Vec<&str> = dump["command"]["subcommands"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|command| command["commandName"].as_str())
        .collect();
    for file in trail_mcp::skill::files() {
        for named in file.markdown.split("`trail ").skip(1) {
            let name: String = named
                .chars()
                .take_while(|character| character.is_ascii_lowercase() || *character == '-')
                .collect();
            if !name.is_empty() {
                assert!(subcommands.contains(&name.as_str()), "{}: trail {name}", file.path);
            }
        }
    }
}

#[test]
fn the_mcp_client_identity_is_explicit_and_recognizable() {
    let identity = ClientIdentityDetector::mcp();
    assert_eq!(identity.kind, api::ClientKind::Mcp);
    assert!(identity.instance_id.starts_with("mcp-"), "{}", identity.instance_id);
    assert!(identity.instance_id.len() > "mcp-".len(), "{}", identity.instance_id);
}
