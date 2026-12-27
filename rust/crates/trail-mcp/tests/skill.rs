//! The skill, its installation and the agents it is installed for.
use std::collections::HashSet;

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

#[test]
fn registers_through_the_agents_own_command() {
    let home = tempfile::tempdir().unwrap();
    let environment = Environment::new();
    let configuration = TrailAgent::ClaudeCode.mcp_configuration(home.path(), &environment);
    let write = |command: &str| {
        std::fs::write(&configuration, format!(r#"{{"mcpServers":{{"trail":{{"command":"{command}"}}}}}}"#)).unwrap();
    };
    write("/Users/dev/other/trail");

    let calls = std::cell::RefCell::new(Vec::new());
    let state = agent_integration::register(
        TrailAgent::ClaudeCode,
        home.path(),
        &environment,
        "/Users/dev/bin/trail",
        &|program, arguments| {
            calls.borrow_mut().push(format!("{program} {}", arguments.join(" ")));
            if arguments[1] == "add" {
                write("/Users/dev/bin/trail");
            }
            Ok((0, String::new()))
        },
    );
    assert_eq!(state, Ok(RegistrationState::Registered));
    assert_eq!(
        *calls.borrow(),
        ["claude mcp remove --scope user trail", "claude mcp add --scope user trail -- /Users/dev/bin/trail mcp",]
    );

    let failed = agent_integration::unregister(
        TrailAgent::ClaudeCode,
        home.path(),
        &environment,
        "/Users/dev/bin/trail",
        &|_, _| Ok((1, "no such server\n".to_owned())),
    );
    assert_eq!(failed.unwrap_err().description, "claude mcp remove --scope user trail failed (1): no such server");
}

#[test]
fn reads_the_command_of_the_codex_table_only() {
    let text = "[mcp_servers.other]\ncommand = \"no\"\n\n[mcp_servers.trail]\nargs = [\"mcp\"]\ncommand = '/Users/dev/bin/trail'\n";
    assert_eq!(agent_integration::codex_command(text).as_deref(), Some("/Users/dev/bin/trail"));
    assert_eq!(
        agent_integration::manual_command(TrailAgent::Codex, "/Users/dev/My Tools/trail"),
        "codex mcp add trail -- '/Users/dev/My Tools/trail' mcp"
    );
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
    assert_eq!(steps, [("scenarios-authoring".to_owned(), 7), ("scenarios-example".to_owned(), 5)]);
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
