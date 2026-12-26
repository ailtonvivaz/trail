//! `TrailAgent::is_detected`: the agent's folder or its command, read from a temporary home.

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use trail_mcp::agent_integration::{Environment, TrailAgent};

fn make_executable(name: &str, directory: &Path) {
    fs::create_dir_all(directory).unwrap();
    let file = directory.join(name);
    fs::write(&file, "#!/bin/sh\n").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o755)).unwrap();
}

/// The fixed folders (`/opt/homebrew/bin`, `/usr/local/bin`) are the real machine's: a negative
/// expectation only holds when the agent is not installed there.
fn installed_in_fixed_folders(agent: TrailAgent) -> bool {
    ["/opt/homebrew/bin", "/usr/local/bin"].iter().any(|folder| {
        fs::metadata(Path::new(folder).join(agent.binary_name()))
            .is_ok_and(|file| file.is_file() && file.permissions().mode() & 0o111 != 0)
    })
}

fn environment(entries: &[(&str, &Path)]) -> Environment {
    entries.iter().map(|(key, value)| ((*key).to_owned(), value.display().to_string())).collect()
}

#[test]
fn the_agents_folder_detects_it_wherever_the_environment_puts_the_folder() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path();
    fs::create_dir_all(home.join(".claude")).unwrap();
    assert!(TrailAgent::ClaudeCode.is_detected(home, &Environment::new()));

    let custom = home.join("elsewhere");
    fs::create_dir_all(&custom).unwrap();
    assert!(TrailAgent::Codex.is_detected(home, &environment(&[("CODEX_HOME", &custom)])));
    // `CODEX_HOME` replaces `~/.codex`: a missing custom folder is not rescued by the default one.
    fs::create_dir_all(home.join(".codex")).unwrap();
    if !installed_in_fixed_folders(TrailAgent::Codex) {
        let missing = home.join("missing");
        assert!(!TrailAgent::Codex.is_detected(home, &environment(&[("CODEX_HOME", &missing)])));
    }
}

#[test]
fn a_command_in_path_or_in_local_bin_detects_the_agent() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path();
    if !installed_in_fixed_folders(TrailAgent::ClaudeCode) {
        assert!(!TrailAgent::ClaudeCode.is_detected(home, &Environment::new()));
    }

    let bin = home.join("tools/bin");
    make_executable("claude", &bin);
    let path = Environment::from([("PATH".to_owned(), format!("/nonexistent:{}", bin.display()))]);
    assert!(TrailAgent::ClaudeCode.is_detected(home, &path));

    make_executable("codex", &home.join(".local/bin"));
    assert!(TrailAgent::Codex.is_detected(home, &Environment::new()));
}

#[test]
fn a_file_that_is_not_executable_does_not_count_as_the_command() {
    let home = tempfile::tempdir().unwrap();
    let home = home.path();
    let bin = home.join("bin");
    fs::create_dir_all(&bin).unwrap();
    fs::write(bin.join("claude"), "").unwrap();
    if !installed_in_fixed_folders(TrailAgent::ClaudeCode) {
        assert!(!TrailAgent::ClaudeCode.is_detected(home, &environment(&[("PATH", &bin)])));
    }
}
