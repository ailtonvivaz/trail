use crate::host_texts;

use host_texts::comparable;
use trail_args::{Context, parse};
use trail_cli::TrailCommand;

#[test]
fn wrong_invocations_print_what_is_expected() {
    let golden: serde_json::Value = serde_json::from_str(include_str!("golden/cli-parse-errors.json")).unwrap();
    let root = TrailCommand::command();
    let context = Context { columns: 80, shell: None };
    for (line, expected) in golden.as_object().unwrap() {
        // These reach a command's own checks, which run after parsing.
        if expected["exit"] == 1 {
            continue;
        }
        let arguments: Vec<String> = line.split_whitespace().map(str::to_owned).collect();
        let Err(exit) = parse(&root, &arguments, &context) else {
            panic!("{line:?} ran a command");
        };
        assert_eq!(exit.code, expected["exit"].as_i64().unwrap() as i32, "{line:?}");
        let cut = |s: &str| s.chars().take(1400).collect::<String>();
        let texts = |s: &str| cut(&comparable(s));
        assert_eq!(texts(&exit.stdout), texts(expected["stdout"].as_str().unwrap()), "{line:?}");
        assert_eq!(comparable(&exit.stderr), comparable(expected["stderr"].as_str().unwrap()), "{line:?}");
    }
}
