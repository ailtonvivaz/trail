//! Who a client says it is, and how that name travels.

use std::collections::HashMap;

use trail_api::{ClientKind, ProtocolVersion};
use trail_client::wire::{CLIENT_NAME_HEADER, client_name_header_value};
use trail_client::{
    ClientIdentityDetector, ClientParentProcess, DaemonEndpoint, KnownAgent, TrailClient, TrailClientConfiguration,
    TrailClientIdentity,
};

const FALLBACK: &str = "cli-fallback";

fn cli(environment: &[(&str, &str)], parents: &[ClientParentProcess], fallback: &str) -> TrailClientIdentity {
    let environment: HashMap<&str, &str> = environment.iter().copied().collect();
    ClientIdentityDetector::cli(&|key| environment.get(key).map(|value| (*value).to_owned()), parents, fallback)
}

fn process(pid: i32, path: &str) -> ClientParentProcess {
    ClientParentProcess::new(pid, path, &[])
}

#[test]
fn a_launcher_names_independent_tasks_across_fresh_cli_processes() {
    for key in ["TRAIL_SESSION_ID", "CODEX_THREAD_ID"] {
        let identity = |task: &str, pid: i32| {
            cli(&[(key, task), ("TERM_SESSION_ID", "shared")], &[process(pid, "codex")], FALLBACK)
        };
        assert_eq!(identity("first", 1), identity("first", 2));
        assert_ne!(identity("first", 1), identity("second", 1));
    }
}

#[test]
fn a_claude_code_session_gives_one_identity_for_the_whole_session() {
    let environment = [
        ("CLAUDECODE", "1"),
        ("CLAUDE_CODE_SESSION_ID", "8a65f2da-77c3-4fac-9ce9-d0d995f7ca8a"),
        ("CLAUDE_PID", "79582"),
    ];
    let first = cli(&environment, &[], "cli-a");
    assert_eq!(first, cli(&environment, &[], "cli-b"));
    assert_eq!(first.instance_id, "cli-claude-8a65f2da-77c3-4fac-9ce9-d0d995f7ca8a");
    assert_eq!(first.name.as_deref(), Some("Claude Code"));
    assert_eq!(first.kind, ClientKind::Cli);
}

#[test]
fn claude_code_without_a_session_falls_back_to_its_pid() {
    let identity = cli(&[("CLAUDECODE", "1"), ("CLAUDE_PID", "79582")], &[], FALLBACK);
    assert_eq!(identity.instance_id, "cli-claude-pid-79582");
}

#[test]
fn an_unsafe_session_id_is_not_used() {
    let identity = cli(&[("CLAUDECODE", "1"), ("CLAUDE_CODE_SESSION_ID", "a b/../c")], &[], FALLBACK);
    assert_eq!(identity.instance_id, FALLBACK);
    assert_eq!(identity.name, None);
}

#[test]
fn an_agent_among_the_parent_processes_is_found() {
    let chain = [process(10, "/bin/zsh"), process(20, "/opt/homebrew/bin/codex")];
    let identity = cli(&[("TERM_PROGRAM", "ghostty")], &chain, FALLBACK);
    assert_eq!(identity.instance_id, "cli-codex-pid-20");
    assert_eq!(identity.name.as_deref(), Some("Codex"));
}

#[test]
fn the_terminal_names_the_cli_when_no_agent_drives_it() {
    let identity = cli(&[("TERM_PROGRAM", "Apple_Terminal")], &[process(10, "/bin/zsh")], FALLBACK);
    // Every command in the same shell is one client.
    assert_eq!(identity.instance_id, "cli-term-pid-10");
    assert_eq!(identity.name.as_deref(), Some("Terminal"));
}

#[test]
fn a_terminal_session_id_names_one_client_per_session() {
    let identity = cli(
        &[("TERM_PROGRAM", "Apple_Terminal"), ("TERM_SESSION_ID", "w0t0p0:ABC-123")],
        &[process(10, "/bin/zsh")],
        FALLBACK,
    );
    assert_eq!(identity.instance_id, "cli-term-w0t0p0-ABC-123");
}

#[test]
fn an_agent_run_by_an_interpreter_is_found_by_its_arguments() {
    let chain = [
        process(10, "/bin/zsh"),
        ClientParentProcess::new(
            20,
            "/opt/homebrew/bin/node",
            &["node", "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/gemini.js"],
        ),
    ];
    let identity = cli(&[], &chain, FALLBACK);
    assert_eq!(identity.name.as_deref(), Some("Gemini CLI"));
    assert_eq!(identity.instance_id, "cli-gemini-pid-20");
    assert_eq!(KnownAgent::for_executable("/x/codex-aarch64-apple-darwin").map(|agent| agent.name), Some("Codex"));
}

#[test]
fn nothing_names_a_bare_cli() {
    assert_eq!(cli(&[], &[], FALLBACK).name, None);
}

#[test]
fn mcp_client_names_map_to_known_agents() {
    let name = |raw: &str| KnownAgent::for_mcp_client_name(raw).map(|agent| agent.name);
    assert_eq!(name("claude-code"), Some("Claude Code"));
    assert_eq!(name(" Codex "), Some("Codex"));
    assert_eq!(name("some-editor"), None);
}

#[test]
fn names_are_cleaned_and_bounded() {
    let name = |raw: &str| TrailClientIdentity::new(ClientKind::Mcp, "x", Some(raw)).name;
    assert_eq!(name("  \u{07}Claude\nCode ").as_deref(), Some("ClaudeCode"));
    assert_eq!(name("   "), None);
    assert!(name(&"é".repeat(60)).unwrap().len() <= TrailClientIdentity::MAXIMUM_NAME_BYTES);
}

fn endpoint(name: Option<&str>) -> DaemonEndpoint {
    DaemonEndpoint {
        base_url: "http://127.0.0.1:43123".to_owned(),
        canonical_host: "127.0.0.1:43123".to_owned(),
        bearer_token: "token".to_owned(),
        daemon_boot_id: "boot".to_owned(),
        process_id: 1,
        protocol_version: ProtocolVersion::CURRENT,
        client_name: None,
    }
    .naming(name.map(str::to_owned))
}

#[test]
fn the_name_header_is_percent_encoded_utf8() {
    assert_eq!(client_name_header_value(Some("Trail · lane-1")).as_deref(), Some("Trail%20%C2%B7%20lane-1"));
    assert_eq!(client_name_header_value(Some("Claude Code")).as_deref(), Some("Claude%20Code"));
    assert_eq!(client_name_header_value(None), None);
    assert_eq!(client_name_header_value(Some("  \n ")), None);
}

#[test]
fn requests_and_upgrades_carry_the_name_only_when_there_is_one() {
    let named = |name| {
        endpoint(name).identity_headers().into_iter().find(|(key, _)| *key == CLIENT_NAME_HEADER).map(|(_, v)| v)
    };
    assert_eq!(named(Some("Codex")).as_deref(), Some("Codex"));
    assert_eq!(named(None), None);
}

fn configuration() -> TrailClientConfiguration {
    TrailClientConfiguration::new(std::env::temp_dir().join("trail-identity-unused"), None)
}

#[test]
fn every_copy_of_a_client_sees_a_rename() {
    let client = TrailClient::new(configuration(), ClientKind::Mcp, "mcp-1");
    let copy = client.clone();
    assert_eq!(copy.client_name(), None);
    client.set_client_name(Some("Claude Code"));
    assert_eq!(copy.client_name().as_deref(), Some("Claude Code"));
    client.set_client_name(Some("\u{7}"));
    assert_eq!(copy.client_name(), None);
}

#[test]
fn a_client_built_from_an_identity_carries_its_kind_instance_and_name() {
    let identity = TrailClientIdentity::new(ClientKind::Cli, "cli-claude-s1", Some("Claude Code"));
    let client = TrailClient::identified(configuration(), &identity);
    assert_eq!(client.client_kind, ClientKind::Cli);
    assert_eq!(client.client_instance_id, "cli-claude-s1");
    assert_eq!(client.client_name().as_deref(), Some("Claude Code"));
}

#[test]
fn mcp_client_info_names_show_as_the_known_agent_or_as_sent() {
    let shown = ClientIdentityDetector::mcp_display_name;
    assert_eq!(shown("claude-code").as_deref(), Some("Claude Code"));
    assert_eq!(shown("codex-mcp-client").as_deref(), Some("Codex"));
    assert_eq!(shown("my-tool").as_deref(), Some("my-tool"));
    assert_eq!(shown(""), None);
    assert!(ClientIdentityDetector::mcp().instance_id.starts_with("mcp-"));
}
