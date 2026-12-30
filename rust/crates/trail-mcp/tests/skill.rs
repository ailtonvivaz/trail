//! The skill, its installation and the agents it is installed for.
use std::collections::HashSet;
use std::path::{Path, PathBuf};

use trail_mcp::agent_integration::{self, Environment, RegistrationState, TrailAgent};
use trail_mcp::skill::{self, installation};
use trail_mcp::{TrailToolset, catalog, instructions, toolsets};

use crate::schema;

#[test]
fn every_tool_is_in_exactly_one_toolset_and_has_its_command() {
    let tools = catalog::current();
    let listed: Vec<&str> = TrailToolset::ALL.iter().flat_map(|toolset| toolset.tool_names()).collect();
    assert_eq!(listed.len(), tools.len());
    assert_eq!(listed.iter().collect::<HashSet<_>>().len(), listed.len());
    for tool in &tools {
        assert!(toolsets::toolset_containing(&tool.name).is_some(), "{}", tool.name);
        assert!(skill::cli_command(&tool.name).is_some(), "{}", tool.name);
    }
    assert_eq!(skill::CLI_COMMANDS.len(), tools.len());
    assert_eq!(skill::cli_command("list_instances"), Some("trail instance list"));
    assert_eq!(skill::cli_command("discard_instance"), Some("trail instance discard --device <id> --confirm"));
}

#[test]
fn the_skill_is_the_guides_and_one_command_map() {
    let files = skill::files();
    assert!(files.iter().any(|file| file.uri() == "skill://trail/SKILL.md"));
    assert_eq!(files.last().map(|file| file.path.as_str()), Some("references/commands.md"));
    let topics: Vec<&str> = files.iter().filter_map(|file| file.topic()).collect();
    assert_eq!(topics, skill::topics());
    assert_eq!(topics.last(), Some(&"commands"));
    assert!(files[0].markdown.starts_with("---\nname: trail\ndescription: "));
    assert_eq!(skill::markdown(None).as_ref(), Some(&files[0].markdown));
    assert_eq!(skill::markdown(Some("unknown")), None);
    let commands = skill::markdown(Some("commands")).unwrap();
    assert!(commands.contains("\n## basic\n\n- `list_devices` (read) → `trail devices list`\n"), "{commands}");
    assert!(commands.contains("- `erase_app` (erases) → `trail app uninstall|reset|clear-data [--confirm]`"));
    assert!(instructions::INSTRUCTIONS.starts_with("Trail drives iOS and Android apps."));
}

#[test]
fn installs_updates_and_removes_the_skill_without_touching_foreign_folders() {
    let home = tempfile::tempdir().unwrap();
    let environment = Environment::new();
    let files = skill::files();
    let state = || installation::state(TrailAgent::Codex, home.path(), &environment, &files);
    assert_eq!(state(), installation::State::NotInstalled);

    let installed = installation::install(TrailAgent::Codex, home.path(), &environment, false, &files);
    assert_eq!(installed, Ok(installation::State::Installed));
    assert_eq!(state(), installation::State::Installed);

    let directory = installation::directory(TrailAgent::Codex, home.path(), &environment);
    std::fs::write(directory.join("SKILL.md"), "edited").unwrap();
    assert_eq!(state(), installation::State::Outdated);

    std::fs::remove_file(directory.join(installation::MARKER_NAME)).unwrap();
    assert_eq!(state(), installation::State::Foreign("trail is a folder Trail didn't create".to_owned()));
    assert!(installation::install(TrailAgent::Codex, home.path(), &environment, false, &files).is_err());

    let replaced = installation::install(TrailAgent::Codex, home.path(), &environment, true, &files);
    assert_eq!(replaced, Ok(installation::State::Installed));
    let removed = installation::remove(TrailAgent::Codex, home.path(), &environment);
    assert_eq!(removed, Ok(installation::State::NotInstalled));
    assert!(!directory.exists());
    // No staging folder is left behind.
    assert_eq!(std::fs::read_dir(home.path().join(".codex")).unwrap().count(), 1);
}

#[test]
fn an_agent_is_detected_by_its_folder_or_its_command() {
    let home = tempfile::tempdir().unwrap();
    let mut environment = Environment::new();
    std::fs::create_dir(home.path().join(".claude")).unwrap();
    assert!(TrailAgent::ClaudeCode.is_detected(home.path(), &environment));

    let custom = home.path().join("elsewhere");
    std::fs::create_dir(&custom).unwrap();
    environment.insert("CODEX_HOME".to_owned(), custom.display().to_string());
    assert!(TrailAgent::Codex.is_detected(home.path(), &environment));
}

fn executable(home: &Path, folder: &str) -> String {
    let path = home.join(folder).join(trail_host::process::executable_name("trail"));
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, "").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    path.to_str().unwrap().to_owned()
}

fn agent_configuration(home: &Path, agent: TrailAgent) -> PathBuf {
    let path = agent.mcp_configuration(home, &Environment::new());
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    path
}

/// The fake CLI only changes the named registration and keeps another server in the file.
fn write_registration(path: &Path, agent: TrailAgent, command: Option<&str>) {
    let contents = match agent {
        TrailAgent::ClaudeCode => {
            let mut config = serde_json::json!({"mcpServers":{"other":{"command":"example"}}});
            if let Some(command) = command {
                config["mcpServers"]["trail"] = serde_json::json!({
                    "command":command, "args":["mcp"], "type":"stdio", "env":{}
                });
            }
            config.to_string()
        }
        TrailAgent::Codex => {
            let mut config = "[mcp_servers.other]\ncommand = 'example'\n".to_owned();
            if let Some(command) = command {
                let command = serde_json::to_string(command).unwrap();
                config.push_str(&format!("[mcp_servers.trail]\ncommand = {command}\nargs = [\"mcp\"]\n"));
            }
            config
        }
    };
    std::fs::write(path, contents).unwrap();
}

#[test]
fn registers_through_the_agents_own_command() {
    let home = tempfile::tempdir().unwrap();
    let environment = Environment::new();
    let target = executable(home.path(), "My Tools Ω");
    let previous = executable(home.path(), "old");
    for agent in TrailAgent::ALL {
        let configuration = agent_configuration(home.path(), agent);
        write_registration(&configuration, agent, Some(&previous));
        let calls = std::cell::RefCell::new(Vec::new());
        let run = |program: &str, arguments: &[String]| {
            calls.borrow_mut().push(format!("{program} {}", arguments.join(" ")));
            let command = (arguments[1] == "add").then(|| arguments[arguments.len() - 2].as_str());
            write_registration(&configuration, agent, command);
            Ok((0, String::new()))
        };
        for _ in 0..2 {
            assert_eq!(
                agent_integration::register(agent, home.path(), &environment, &target, &run),
                Ok(RegistrationState::Registered)
            );
        }
        let expected = match agent {
            TrailAgent::ClaudeCode => [
                "claude mcp remove --scope user trail".to_owned(),
                format!("claude mcp add --scope user trail -- {target} mcp"),
            ],
            TrailAgent::Codex => ["codex mcp remove trail".to_owned(), format!("codex mcp add trail -- {target} mcp")],
        };
        assert_eq!(*calls.borrow(), expected);
        assert_eq!(agent_integration::registered_command(agent, home.path(), &environment), Ok(Some(target.clone())));
        assert_eq!(
            agent_integration::unregister(agent, home.path(), &environment, &target, &run),
            Ok(RegistrationState::NotRegistered)
        );
    }
}

#[test]
fn reports_the_agents_own_failure_when_removing_this_trail() {
    let home = tempfile::tempdir().unwrap();
    let target = executable(home.path(), "current");
    write_registration(
        &agent_configuration(home.path(), TrailAgent::ClaudeCode),
        TrailAgent::ClaudeCode,
        Some(&target),
    );
    let failed =
        agent_integration::unregister(TrailAgent::ClaudeCode, home.path(), &Environment::new(), &target, &|_, _| {
            Ok((1, "no such server\n".to_owned()))
        });
    assert_eq!(failed.unwrap_err().description, "claude mcp remove --scope user trail failed (1): no such server");
}

#[cfg(unix)]
#[test]
fn reconnecting_preserves_an_existing_link_to_the_same_trail() {
    let home = tempfile::tempdir().unwrap();
    let target = executable(home.path(), "current");
    let link = home.path().join("trail");
    std::os::unix::fs::symlink(&target, &link).unwrap();
    let agent = TrailAgent::ClaudeCode;
    write_registration(&agent_configuration(home.path(), agent), agent, link.to_str());
    let result = agent_integration::register(agent, home.path(), &Environment::new(), &target, &|_, _| {
        panic!("unexpected write")
    });
    assert_eq!(result, Ok(RegistrationState::Registered));
}

#[test]
fn an_unreadable_file_is_never_treated_as_an_empty_registration() {
    let home = tempfile::tempdir().unwrap();
    let target = executable(home.path(), "current");
    let environment = Environment::new();
    for agent in TrailAgent::ALL {
        let path = agent_configuration(home.path(), agent);
        std::fs::write(&path, [0xff]).unwrap();
        let RegistrationState::Unreadable(reason) = agent_integration::state(agent, home.path(), &environment, &target)
        else {
            panic!("expected an unreadable configuration")
        };
        let failed =
            agent_integration::register(agent, home.path(), &environment, &target, &|_, _| panic!("unexpected write"));
        assert_eq!(failed.unwrap_err().description, reason);
        assert_eq!(std::fs::read(&path).unwrap(), [0xff]);
    }
}

#[test]
fn custom_registrations_survive_connect_and_remove() {
    let home = tempfile::tempdir().unwrap();
    let target = executable(home.path(), "current");
    let environment = Environment::new();
    let cases = [
        (TrailAgent::ClaudeCode, r#"{"mcpServers":{"trail":{"command":"trail","args":["mcp","--extra"]}}}"#),
        (
            TrailAgent::ClaudeCode,
            r#"{"mcpServers":{"trail":{"command":"trail","args":["mcp"],"env":{"MODE":"example"}}}}"#,
        ),
        (TrailAgent::ClaudeCode, r#"{"mcpServers":{"trail":{"command":"wrapper","args":["mcp"]}}}"#),
        (TrailAgent::ClaudeCode, r#"{"mcpServers":{"trail":{"url":"https://example.com"}}}"#),
        (TrailAgent::ClaudeCode, r#"{"mcpServers":{"trail":{"command":"trail","args":["mcp"],"timeout":10}}}"#),
        (TrailAgent::Codex, "[mcp_servers.trail]\ncommand = 'trail'\nargs = ['mcp', '--extra']"),
        (
            TrailAgent::Codex,
            "[mcp_servers.trail]\ncommand = 'trail'\nargs = ['mcp']\n[mcp_servers.trail.env]\nMODE = 'example'",
        ),
        (TrailAgent::Codex, "[mcp_servers.'trail']\ncommand = 'trail'\nargs = ['mcp']"),
        (TrailAgent::Codex, "[mcp_servers.\"tr\\u0061il\"]\ncommand = 'trail'\nargs = ['mcp']"),
        (TrailAgent::Codex, "\u{feff}[mcp_servers.trail]\ncommand = 'trail'\nargs = ['mcp']\nenabled = false"),
        (TrailAgent::Codex, "mcp_servers.trail = { command = 'example' }"),
        (TrailAgent::Codex, "[mcp_servers]\ntrail = { command = 'example' }"),
        (TrailAgent::Codex, "[mcp_servers.trail]\ncommand = 'trail'\nargs = ['mcp']\nenabled = false"),
    ];
    for (agent, contents) in cases {
        let path = agent_configuration(home.path(), agent);
        std::fs::write(&path, contents).unwrap();
        assert_eq!(
            agent_integration::status(agent, home.path(), &environment, &target),
            (RegistrationState::Customized, None)
        );
        for change in [agent_integration::register, agent_integration::unregister] {
            let error =
                change(agent, home.path(), &environment, &target, &|_, _| panic!("unexpected write")).unwrap_err();
            assert_eq!(
                error.description,
                format!(
                    "The trail MCP server has custom settings. Manage it with {} to keep those settings.",
                    agent.binary_name()
                )
            );
        }
        assert_eq!(std::fs::read_to_string(&path).unwrap(), contents);
    }
}

#[test]
fn a_missing_destination_or_another_installations_removal_leaves_the_registration_intact() {
    let home = tempfile::tempdir().unwrap();
    let environment = Environment::new();
    let previous = executable(home.path(), "previous");
    let target = executable(home.path(), "current");
    let missing = home.path().join("missing").join(trail_host::process::executable_name("trail"));
    let missing = missing.to_str().unwrap();
    for agent in TrailAgent::ALL {
        let path = agent_configuration(home.path(), agent);
        write_registration(&path, agent, Some(&previous));
        let original = std::fs::read(&path).unwrap();
        let failed =
            agent_integration::register(agent, home.path(), &environment, missing, &|_, _| panic!("unexpected write"));
        assert_eq!(
            failed.unwrap_err().description,
            format!("Check that {missing} is an absolute path to the Trail executable.")
        );
        let failed = agent_integration::unregister(agent, home.path(), &environment, &target, &|_, _| {
            panic!("unexpected write")
        });
        assert_eq!(
            failed.unwrap_err().description,
            format!(
                "The MCP server uses {previous}. Remove it with that copy of Trail or with {}.",
                agent.binary_name()
            )
        );
        assert_eq!(std::fs::read(&path).unwrap(), original);
    }
}

#[test]
fn a_failed_replacement_restores_the_previous_command_only_if_the_slot_is_still_empty() {
    let home = tempfile::tempdir().unwrap();
    let environment = Environment::new();
    let previous = executable(home.path(), "previous");
    let target = executable(home.path(), "current");
    for agent in TrailAgent::ALL {
        let path = agent_configuration(home.path(), agent);
        for concurrent in [None, Some("trail")] {
            write_registration(&path, agent, Some(&previous));
            let calls = std::cell::RefCell::new(Vec::new());
            let result = agent_integration::register(agent, home.path(), &environment, &target, &|_, arguments| {
                calls.borrow_mut().push(arguments.to_vec());
                if arguments[1] == "remove" {
                    write_registration(&path, agent, None);
                } else if arguments[arguments.len() - 2] == target {
                    write_registration(&path, agent, concurrent);
                    return Ok((1, "failed".to_owned()));
                } else {
                    write_registration(&path, agent, Some(&arguments[arguments.len() - 2]));
                }
                Ok((0, String::new()))
            });
            let mut expected =
                vec![agent_integration::remove_arguments(agent), agent_integration::add_arguments(agent, &target)];
            let recovery = if concurrent.is_none() {
                expected.push(agent_integration::add_arguments(agent, &previous));
                "The previous MCP server was restored."
            } else {
                "The MCP server changed. Check the agent’s settings before trying again."
            };
            assert_eq!(
                result.unwrap_err().description,
                format!("{} {} failed (1): failed {recovery}", agent.binary_name(), expected[1].join(" "))
            );
            assert_eq!(*calls.borrow(), expected);
            let restored = concurrent.unwrap_or(&previous);
            assert_eq!(
                agent_integration::registered_command(agent, home.path(), &environment),
                Ok(Some(restored.to_owned()))
            );
        }
    }
}

#[test]
fn reads_the_command_of_the_codex_table_only() {
    let text = "[mcp_servers.other]\ncommand = \"no\"\n\n[mcp_servers.trail]\nargs = [\"mcp\"]\ncommand = '/Users/dev/bin/trail'\n";
    assert_eq!(agent_integration::codex_command(text).as_deref(), Some("/Users/dev/bin/trail"));
    for value in [r#""C:\\Program Files\\Tools Ω\\trail.exe""#, r#"'C:\Program Files\Tools Ω\trail.exe'"#] {
        let text = format!("[mcp_servers.trail]\r\ncommand = {value}\r\nargs = ['mcp']\r\n");
        assert_eq!(agent_integration::codex_command(&text).as_deref(), Some(r"C:\Program Files\Tools Ω\trail.exe"));
    }
    assert_eq!(
        agent_integration::manual_command(TrailAgent::Codex, "/Users/dev/My Tools/trail"),
        "codex mcp add trail -- '/Users/dev/My Tools/trail' mcp"
    );
}

#[cfg(windows)]
#[test]
fn mixed_case_environment_names_select_the_agents_own_configuration_on_windows() {
    let home = tempfile::tempdir().unwrap();
    let folder = home.path().join("Custom Profile");
    let environment = Environment::from([
        ("Codex_Home".to_owned(), folder.display().to_string()),
        ("Claude_Config_Dir".to_owned(), folder.display().to_string()),
    ]);
    assert_eq!(TrailAgent::Codex.mcp_configuration(home.path(), &environment), folder.join("config.toml"));
    assert_eq!(TrailAgent::ClaudeCode.mcp_configuration(home.path(), &environment), folder.join(".claude.json"));
}

#[cfg(windows)]
#[test]
fn a_windows_launcher_identifies_only_its_selected_generation() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().join("Trail Ω");
    let launcher = executable(home.path(), "Trail Ω");
    let active = "a".repeat(32);
    let previous = "b".repeat(32);
    let selected = executable(&root.join("versions"), &active);
    let other = executable(&root.join("versions"), &previous);
    std::fs::write(root.join("versions").join(&active).join("traild.exe"), "").unwrap();
    let receipt = serde_json::json!({
        "schemaVersion":1, "source":"native", "version":"1.2.3", "active":active, "previous":previous,
        "archiveSha256":"0".repeat(64), "cliRequested":true, "desktopRequested":false, "pathAdded":false,
    });
    std::fs::write(root.join("installation.json"), receipt.to_string()).unwrap();
    assert!(agent_integration::same_executable(&launcher, &selected));
    assert!(agent_integration::same_executable(&selected, &launcher));
    assert!(!agent_integration::same_executable(&launcher, &other));
    let agent = TrailAgent::Codex;
    write_registration(&agent_configuration(home.path(), agent), agent, Some(&launcher));
    let result = agent_integration::register(agent, home.path(), &Environment::new(), &selected, &|_, _| {
        panic!("unexpected write")
    });
    assert_eq!(result, Ok(RegistrationState::Registered));
    std::fs::write(root.join("installation.json"), "{}").unwrap();
    assert!(!agent_integration::same_executable(&launcher, &selected));
}

/// Trail Desktop installs the skill from Swift and embeds this file instead of the tool catalog.
#[test]
fn the_checked_in_command_map_is_the_one_of_the_catalog() {
    let commands = skill::markdown(Some("commands")).unwrap();
    assert!(
        commands == include_str!("../../../../Contracts/skill-commands.md"),
        "the tool catalog changed: run `trail guide commands > Contracts/skill-commands.md`"
    );
}

#[test]
fn the_guides_name_only_tools_this_trail_serves() {
    const VERBS: &[&str] = &[
        "get",
        "list",
        "set",
        "start",
        "stop",
        "launch",
        "terminate",
        "install",
        "select",
        "erase",
        "export",
        "use",
        "release",
        "take",
        "forget",
        "connect",
        "disconnect",
        "restart",
        "run",
        "cancel",
        "probe",
        "show",
        "rotate",
        "save",
        "delete",
        "control",
        "respond",
        "perform",
        "capture",
        "transfer",
        "sample",
        "disable",
        "remove",
        "reset",
        "repair",
        "confirm",
        "wait",
    ];
    // Operation values that share a verb prefix with a tool name are not tool names.
    const OPERATIONS: &[&str] = &["start_video", "stop_video", "restart_service"];
    let tools = catalog::current();
    let served: HashSet<&str> = tools.iter().map(|tool| tool.name.as_str()).collect();
    let mut unknown = Vec::new();
    for file in skill::files() {
        for word in file.markdown.split('`') {
            let named = word.split_once('_').is_some_and(|(verb, rest)| {
                VERBS.contains(&verb) && rest.chars().all(|letter| letter.is_ascii_lowercase() || letter == '_')
            });
            if named && !OPERATIONS.contains(&word) && !served.contains(word) {
                unknown.push(format!("{} names {word}", file.path));
            }
        }
    }
    assert_eq!(unknown, Vec::<String>::new());
}

/// What `](…)` points at in a guide.
fn links(markdown: &str) -> Vec<&str> {
    markdown.split("](").skip(1).filter_map(|rest| rest.split_once(')')).map(|(link, _)| link).collect()
}

#[test]
fn every_guide_is_small_and_reachable_from_the_entry_of_its_skill() {
    for package in skill::packages(&skill::files()) {
        let text = |path: &str| {
            let file = package.files.iter().find(|file| file.path == path);
            file.map(|file| file.markdown.as_str()).unwrap_or_else(|| panic!("{}/{path} is missing", package.name))
        };
        let entry = text("SKILL.md");
        assert!(entry.len() <= 2_900, "{} should defer details to references", package.name);
        assert!(entry.starts_with(&format!("---\nname: {}\ndescription: ", package.name)));
        let mut pending = vec!["SKILL.md".to_owned()];
        if package.name == skill::NAME {
            assert!(entry.contains("`trail guide commands`"));
            pending.push("references/commands.md".to_owned());
        }
        let mut visited = HashSet::new();
        while let Some(path) = pending.pop() {
            if visited.insert(path.clone()) {
                assert!(text(&path).len() < 16_000, "{}/{path} does not fit one read of an agent", package.name);
                let folder = path.rsplit_once('/').map(|(folder, _)| format!("{folder}/")).unwrap_or_default();
                pending.extend(links(text(&path)).iter().map(|link| format!("{folder}{link}")));
            }
        }
        assert_eq!(visited, package.files.iter().map(|file| file.path.clone()).collect(), "{}", package.name);
    }
}

#[test]
fn every_scenario_example_parses_with_the_reader_that_runs_it() {
    let mut steps = Vec::new();
    for file in skill::guides() {
        for example in file.markdown.split("```yaml\n").skip(1) {
            let source = example.split("```").next().unwrap();
            let scenario = trail_workspace::ScenarioParser::parse(source).unwrap_or_else(|error| panic!("{error:?}"));
            steps.push((file.topic().unwrap().to_owned(), scenario.steps.len()));
        }
    }
    steps.sort();
    assert_eq!(
        steps,
        [
            ("scenarios-authoring".to_owned(), 2),
            ("scenarios-authoring".to_owned(), 5),
            ("scenarios-authoring".to_owned(), 7),
            ("scenarios-example".to_owned(), 5)
        ]
    );
}

#[test]
fn every_call_example_matches_the_tools_input_schema() {
    let tools = catalog::current();
    for (topic, name) in [
        ("workflow", "tap"),
        ("testing-waits", "wait_for_element"),
        ("accessibility-reader", "get_screen_reader"),
        ("evidence-video", "capture_screen"),
        ("accessibility-tree", "get_accessibility_tree"),
        ("accessibility-speech", "get_screen_reader"),
        ("accessibility-rotor", "perform_screen_reader_action"),
    ] {
        let guide = skill::markdown(Some(topic)).unwrap();
        let example = guide.split("```json\n").nth(1).unwrap().split("```").next().unwrap();
        let arguments: serde_json::Value = serde_json::from_str(example).unwrap();
        let tool = tools.iter().find(|tool| tool.name == name).unwrap();
        assert_eq!(schema::violations(&arguments, &tool.input_schema), Vec::<String>::new(), "{topic}");
    }
}
