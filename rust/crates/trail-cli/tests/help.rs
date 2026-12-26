use trail_args::{Context, parse};
use trail_cli::TrailCommand;

#[test]
fn every_help_text_matches() {
    let golden: serde_json::Value = serde_json::from_str(include_str!("golden/cli-help-texts.json")).unwrap();
    let root = TrailCommand::command();
    let context = Context { columns: 80, shell: None };
    let mut wrong = Vec::new();
    for (path, expected) in golden.as_object().unwrap() {
        let mut arguments: Vec<String> = path.split_whitespace().map(str::to_owned).collect();
        arguments.push("--help".into());
        let got = match parse(&root, &arguments, &context) {
            Ok(_) => String::from("<ran>"),
            Err(exit) => exit.stdout + &exit.stderr,
        };
        let want = format!("{}{}", expected["stdout"].as_str().unwrap(), expected["stderr"].as_str().unwrap());
        if comparable(&got) != comparable(&want) {
            wrong.push((path.clone(), got, want));
        }
    }
    for (path, got, want) in wrong.iter().take(4) {
        println!("=== {path}\n--- got\n{got}\n--- want\n{want}");
    }
    assert!(
        wrong.is_empty(),
        "{} of {} differ: {:?}",
        wrong.len(),
        golden.as_object().unwrap().len(),
        wrong.iter().map(|w| &w.0).collect::<Vec<_>>()
    );
}

#[test]
fn the_dumped_tree_matches() {
    let golden: serde_json::Value = serde_json::from_str(include_str!("golden/cli-help.json")).unwrap();
    let arguments = ["--experimental-dump-help".to_owned()];
    let context = Context { columns: 80, shell: None };
    let Err(exit) = parse(&TrailCommand::command(), &arguments, &context) else {
        panic!("the dump request ran a command");
    };
    let dump = exit.stdout.replace(trail_base::THIS_HOST, "this Mac").replace(trail_base::THE_HOST, "the Mac");
    let got: serde_json::Value = serde_json::from_str(&dump).unwrap();
    compare("trail", &got["command"], &golden["command"]);
    assert_eq!(got["serializationVersion"], golden["serializationVersion"]);
}

/// The golden texts are the Mac's. Another host has its own name in them, so its lines break elsewhere.
fn comparable(help: &str) -> String {
    if cfg!(target_os = "macos") {
        return help.to_owned();
    }
    let words = help.split_whitespace().collect::<Vec<_>>().join(" ");
    words.replace(trail_base::THIS_HOST, "this Mac").replace(trail_base::THE_HOST, "the Mac")
}

/// Reports the first command that differs instead of the whole tree.
fn compare(path: &str, got: &serde_json::Value, want: &serde_json::Value) {
    for key in
        ["commandName", "abstract", "discussion", "defaultSubcommand", "shouldDisplay", "arguments", "superCommands"]
    {
        assert_eq!(got[key], want[key], "{path}: {key}");
    }
    let children = |v: &serde_json::Value| v["subcommands"].as_array().cloned().unwrap_or_default();
    let names = |v: &serde_json::Value| {
        children(v).iter().map(|c| c["commandName"].as_str().unwrap_or_default().to_owned()).collect::<Vec<_>>()
    };
    assert_eq!(names(got), names(want), "{path}: subcommands");
    for (g, w) in children(got).iter().zip(children(want)) {
        compare(&format!("{path} {}", w["commandName"].as_str().unwrap_or_default()), g, &w);
    }
}
