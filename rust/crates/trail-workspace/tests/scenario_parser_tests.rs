//! Reading Scenario files: the corpus, the model and hostile text.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::PathBuf;

use trail_tool_calls::{ToolCallDecoder, ToolCallObject, ToolCallValue};
use trail_workspace::{
    Scenario, ScenarioDiagnosticCode as Code, ScenarioDiagnosticLimit, ScenarioDiagnosticLimitKind as Kind,
    ScenarioLimits, ScenarioParser, ScenarioSourcePosition, ScenarioValidationFailure, ScenarioVariable,
};

/// The corpus both implementations are proven on.
const CORPUS: &str = "tests/fixtures";

fn fixtures(folder: &str, extensions: &[&str]) -> Vec<PathBuf> {
    let directory = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(CORPUS).join(folder);
    let mut files: Vec<PathBuf> = fs::read_dir(directory)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.extension().is_some_and(|extension| extensions.iter().any(|one| extension == *one)))
        .collect();
    files.sort();
    files
}

fn parse(name: &str) -> Scenario {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(CORPUS).join(name);
    ScenarioParser::parse(&fs::read_to_string(path).unwrap()).unwrap()
}

fn read(source: &str) -> Scenario {
    ScenarioParser::parse(source).unwrap_or_else(|failure| panic!("{failure}"))
}

fn failure(source: &str) -> ScenarioValidationFailure {
    match ScenarioParser::parse(source) {
        Ok(scenario) => panic!("parsed: {scenario:?}"),
        Err(failure) => failure,
    }
}

fn scenario(vars: &str, steps: &str) -> String {
    format!("name: S\napp: a.b\n{vars}steps:\n{steps}\n")
}

fn at(line: usize, column: usize) -> ScenarioSourcePosition {
    ScenarioSourcePosition::new(line, column)
}

fn positions(failure: &ScenarioValidationFailure) -> Vec<ScenarioSourcePosition> {
    failure.diagnostics.iter().map(|diagnostic| diagnostic.position).collect()
}

fn limits(failure: &ScenarioValidationFailure) -> Vec<Option<ScenarioDiagnosticLimit>> {
    failure.diagnostics.iter().map(|diagnostic| diagnostic.limit).collect()
}

fn object(pairs: &[(&str, &str)]) -> ToolCallValue {
    ToolCallValue::Object(pairs.iter().map(|(key, value)| ((*key).to_owned(), (*value).into())).collect())
}

#[test]
fn every_file_of_the_valid_corpus_parses() {
    let files = fixtures("valid", &["trail", "json"]);
    let examples = files.iter().filter(|path| path.file_name().unwrap().to_string_lossy().starts_with("example-"));
    assert_eq!(examples.count(), 4);
    for path in files {
        let outcome = ScenarioParser::parse(&fs::read_to_string(&path).unwrap());
        assert!(outcome.is_ok(), "{path:?}: {}", outcome.unwrap_err());
    }
}

/// Each invalid file has a sidecar `.expect`: one `line:column fragment` per diagnostic it must
/// report (`?` when only the fragment is checked).
#[test]
fn every_invalid_file_reports_its_error_at_the_expected_line_and_column() {
    let files = fixtures("invalid", &["trail", "json"]);
    assert!(files.len() >= 23);
    let mut wrong = Vec::new();
    for path in files {
        let expected = fs::read_to_string(path.with_extension("expect")).unwrap();
        let failure = failure(&fs::read_to_string(&path).unwrap());
        for line in expected.lines().filter(|line| !line.is_empty()) {
            let (position, fragment) = line.split_once(' ').unwrap();
            let found = failure.diagnostics.iter().any(|diagnostic| {
                (position == "?" || diagnostic.position.to_string() == position)
                    && diagnostic.message.contains(fragment)
            });
            if !found {
                wrong.push(format!("{}: expected {line}; got {failure}", path.display()));
            }
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn plain_scalars_are_true_false_null_numbers_or_text() {
    let scenario = parse("valid/raw-scalars.trail");
    assert_eq!(scenario.steps[0].call["tap"], object(&[("query", "no")]));
    assert_eq!(scenario.steps[1].call["tap"], object(&[("query", "1.0")]));
    assert_eq!(scenario.steps[3].call["type_text"], object(&[("text", "0x10")]));
}

#[test]
fn a_step_keeps_its_tool_modifiers_summary_and_position() {
    let scenario = parse("valid/every-tool.trail");
    assert_eq!(scenario.steps.len(), 25);
    let used: BTreeSet<&str> = scenario.steps.iter().map(|step| step.tool.as_str()).collect();
    assert_eq!(used, ToolCallDecoder::tool_names().collect());
    let save = &scenario.steps[5];
    assert_eq!((save.tool.as_str(), save.title.as_deref()), ("tap", Some("Save the form")));
    assert_eq!(save.summary, "tap \"Salvar\"");
    assert_eq!(save.position, Some(at(16, 5)));
    let declared = |name: &str, default: Option<&str>| ScenarioVariable {
        default_value: default.map(str::to_owned),
        ..ScenarioVariable::new(name)
    };
    assert_eq!(
        scenario.vars,
        [declared("QUERY", Some("pão")), declared("TOKEN", None), declared("EMPTY", Some("")), declared("NONE", None)]
    );
    assert_eq!(scenario.used_variables(), ["QUERY", "TOKEN"]);
    assert_eq!(scenario.erases_data_for(), ["com.example.app"]);
}

#[test]
fn a_step_keeps_its_arguments_and_its_text_without_the_next_steps_comments() {
    let scenario = read(
        "name: Source\napp: com.example.app\nsteps:\n  - title: Open the form\n    tap:\n      query: Form\n    \
         timeout: 5s\n  # About the next one.\n  - go_back\n",
    );
    let sources: Vec<&str> = scenario.steps.iter().map(|step| step.source.as_str()).collect();
    assert_eq!(sources, ["- title: Open the form\n  tap:\n    query: Form\n  timeout: 5s", "- go_back"]);
    let arguments: ToolCallObject =
        [("query".to_owned(), "Form".into()), ("timeout".to_owned(), "5s".into())].into_iter().collect();
    assert_eq!(scenario.steps[0].arguments(), arguments);
    assert!(scenario.steps[1].arguments().is_empty());
}

#[test]
fn a_step_that_does_not_start_its_own_line_is_written_again() {
    let scenario = read(r#"{"name": "J", "app": "a.b", "steps": [{"tap": {"query": "Save"}}, "go_home"]}"#);
    let sources: Vec<&str> = scenario.steps.iter().map(|step| step.source.as_str()).collect();
    assert_eq!(sources, [r#"- {"tap": {"query": "Save"}}"#, r#"- "go_home""#]);
}

#[test]
fn a_step_without_application_acts_on_the_scenarios_app() {
    let scenario = read(
        "name: S\napp: com.example.app\nsteps:\n  - launch_app: {}\n  - launch_app: { applicationId: \
         com.example.other }\n  - tap: { query: Save }\n",
    );
    let launch = |index: usize| scenario.steps[index].call_with_defaults(&scenario.app)["launch_app"].clone();
    assert_eq!(launch(0), object(&[("applicationId", "com.example.app")]));
    assert_eq!(launch(1), object(&[("applicationId", "com.example.other")]));
    assert_eq!(scenario.steps[2].call_with_defaults(&scenario.app), scenario.steps[2].call);
}

#[test]
fn json_reads_through_the_same_path() {
    let scenario = read(
        r#"{"name": "J", "app": "a.b", "steps": [{"tap": {"query": {"label": "Entrar", "role": "button"}}}, {"go_back": {}}]}"#,
    );
    let tools: Vec<&str> = scenario.steps.iter().map(|step| step.tool.as_str()).collect();
    assert_eq!(tools, ["tap", "go_back"]);
}

#[test]
fn each_step_decodes_with_the_runs_values_in_place() {
    let scenario = read(
        "name: S\napp: a.b\nvars:\n  NAME: { secret: true }\nsteps:\n  - fill: { query: Name, text: \"${NAME}\" }\n",
    );
    let values = BTreeMap::from([("NAME".to_owned(), "Ada".to_owned())]);
    let decoded = scenario.decoded_steps(&values).unwrap();
    assert_eq!(decoded.len(), 1);
    assert_eq!(decoded[0].tool, "fill");
    assert_eq!(decoded[0].variables, BTreeSet::from(["NAME".to_owned()]));
    assert_eq!(decoded[0].summary, "fill \"Name\"");
}

#[test]
fn two_variable_names_a_yaml_reader_tags_apart_are_still_a_duplicate_key() {
    for word in ["TRUE", "YES", "NO", "ON", "OFF", "NULL"] {
        let failure = failure(&scenario(&format!("vars:\n  {word}: a\n  \"{word}\": b\n"), "  - go_home"));
        assert!(
            failure.diagnostics.iter().any(|d| d.code == Code::DuplicateKey && d.position == at(5, 3)),
            "{word}: {failure}"
        );
    }
}

#[test]
fn a_repeated_key_in_a_steps_arguments_is_reported() {
    let failure = failure(&scenario("", "  - tap: { query: a, !!str query: b }"));
    assert!(failure.diagnostics.iter().any(|d| d.code == Code::DuplicateKey), "{failure}");
}

#[test]
fn anchors_and_aliases_are_refused_at_their_line_and_column() {
    let anchor = failure(&scenario("vars:\n  A: &a x\n", "  - go_home"));
    assert_eq!(anchor.diagnostics[0].position, at(4, 6));
    assert!(anchor.diagnostics[0].message.contains("anchors"));
    let alias = failure(&scenario("vars:\n  A: x\n  B: *a\n", "  - go_home"));
    assert_eq!(alias.diagnostics[0].position, at(5, 6));
    assert!(alias.diagnostics[0].message.contains("aliases"));
}

#[test]
fn nested_aliases_are_refused_as_text() {
    let mut lines = vec!["name: S".to_owned(), "app: a.b".into(), "vars:".into()];
    lines.push("  L0: &l0 [x, x, x, x, x, x, x, x, x, x]".into());
    for level in 1..=12 {
        let below = vec![format!("*l{}", level - 1); 10].join(", ");
        lines.push(format!("  L{level}: &l{level} [{below}]"));
    }
    lines.extend(["steps:".into(), "  - go_home".into()]);
    let failure = failure(&lines.join("\n"));
    assert_eq!(positions(&failure), [at(4, 7)]);
}

#[test]
fn an_alias_used_as_a_mapping_key_is_refused() {
    let failure = failure("name: S\napp: a.b\nsteps:\n  - ? *x\n    : 1\n");
    assert!(failure.diagnostics[0].message.contains("aliases"));
}

#[test]
fn ampersands_and_stars_that_are_text_stay_valid() {
    let source = concat!(
        "name: Fish & *chips*\n",
        "description: |\n",
        "  Use *bold* and &anchor-looking text here.\n",
        "    - not a list\n",
        "app: a.b\n",
        "vars:\n",
        "  Q: \"*star\"\n",
        "  R: 'it''s &here'\n",
        "steps:\n",
        "  - tap: { query: \"&x\" } # *comment\n",
        "  - tap: { query: a*b }\n",
        "  - tap: { query: 'say \"*\"' }\n",
    );
    let scenario = read(source);
    assert_eq!(scenario.steps.len(), 3);
    assert_eq!(scenario.description.as_deref(), Some("Use *bold* and &anchor-looking text here.\n  - not a list\n"));
}

#[test]
fn a_block_scalar_header_alone_on_its_line_does_not_hide_the_lines_after_it() {
    let failure = failure("name: S\napp: a.b\ndescription:\n  |\n  text\nvars:\n  A: &a x\nsteps:\n  - go_home\n");
    assert_eq!(failure.diagnostics[0].position, at(7, 6));
    assert!(failure.diagnostics[0].message.contains("anchors"));
}

#[test]
fn one_leading_byte_order_mark_is_accepted() {
    let plain = scenario("", "  - go_home");
    assert_eq!(read(&format!("\u{FEFF}{plain}")), read(&plain));
    let marked = failure(&format!("\u{FEFF}{}", scenario("vars:\n  A: &a x\n", "  - go_home")));
    assert_eq!(marked.diagnostics[0].position, at(4, 6));
}

#[test]
fn a_byte_order_mark_after_the_start_is_refused_at_its_position() {
    let middle = failure("name: S\napp: a.b\nvars:\n  A: x\n\u{FEFF}  B: &a x\nsteps:\n  - go_home\n");
    assert_eq!(positions(&middle), [at(5, 1)]);
    assert!(middle.diagnostics[0].message.contains("U+FEFF"));
    let twice = failure(&format!("\u{FEFF}\u{FEFF}{}", scenario("", "  - go_home")));
    assert_eq!(positions(&twice), [at(1, 1)]);
}

#[test]
fn more_asterisks_than_the_limit_are_refused() {
    // A leading space: a `*` right after the quote starts nothing and is not counted.
    let stars = |count: usize| format!(" {}", vec!["*"; count].join(" "));
    let quoted = |text: String| scenario(&format!("vars:\n  A: \"{text}\"\n"), "  - go_home");
    let over = failure(&quoted(stars(ScenarioLimits::ASTERISKS + 1)));
    assert_eq!(positions(&over), [at(4, 8 + 2 * ScenarioLimits::ASTERISKS)]);
    assert!(over.diagnostics[0].message.contains(&ScenarioLimits::ASTERISKS.to_string()));
    assert_eq!(limits(&over), [Some(ScenarioDiagnosticLimit::new(Kind::Aliases, ScenarioLimits::ASTERISKS))]);
    read(&quoted(stars(ScenarioLimits::ASTERISKS)));
    // Inside a word an asterisk starts nothing, however many there are.
    read(&quoted(format!("a{}", "*b".repeat(500))));
}

#[test]
fn a_very_deep_flow_nesting_is_refused_with_a_position() {
    let failure = failure(&scenario("", &format!("  - tap: {{ query: {} }}", "[".repeat(100_000))));
    assert_eq!(failure.diagnostics.len(), 1);
    assert!(failure.diagnostics[0].message.contains(&ScenarioLimits::DEPTH.to_string()));
    assert_eq!(failure.diagnostics[0].code, Code::TooLarge);
    assert_eq!(limits(&failure), [Some(ScenarioDiagnosticLimit::new(Kind::Nesting, ScenarioLimits::DEPTH))]);
    assert_eq!(failure.diagnostics[0].position.line, 4);
}

#[test]
fn a_very_deep_block_nesting_is_refused_with_a_position() {
    let mut lines = vec!["name: S".to_owned(), "app: a.b".into(), "steps:".into()];
    lines.extend((0..500).map(|level| format!("{}- ", " ".repeat(level * 2))));
    let failure = failure(&lines.join("\n"));
    let limit = Some(ScenarioDiagnosticLimit::new(Kind::Nesting, ScenarioLimits::DEPTH));
    assert!(failure.diagnostics.iter().any(|d| d.limit == limit && d.message.contains("deeper than")));
}

#[test]
fn a_file_over_the_size_limit_is_refused_at_its_start() {
    let long = "a".repeat(ScenarioLimits::SOURCE_BYTES);
    let failure = failure(&scenario("", &format!("  - tap: {{ query: {long} }}")));
    assert_eq!(positions(&failure), [at(1, 1)]);
    assert!(failure.diagnostics[0].message.contains(&ScenarioLimits::SOURCE_BYTES.to_string()));
    assert_eq!(limits(&failure), [Some(ScenarioDiagnosticLimit::new(Kind::FileSize, ScenarioLimits::SOURCE_BYTES))]);
}

#[test]
fn a_scalar_over_the_limit_is_refused_at_its_own_position() {
    let long = "a".repeat(ScenarioLimits::SCALAR_BYTES + 1);
    let failure = failure(&scenario("", &format!("  - type_text: {{ text: {long} }}")));
    let limit = Some(ScenarioDiagnosticLimit::new(Kind::Text, ScenarioLimits::SCALAR_BYTES));
    let diagnostic = failure.diagnostics.iter().find(|d| d.limit == limit).unwrap();
    assert_eq!((diagnostic.position.line, diagnostic.code), (4, Code::TooLarge));
}

#[test]
fn more_steps_or_variables_than_the_limits_are_refused_at_the_first_one_over() {
    let steps = vec!["  - go_home"; ScenarioLimits::STEPS + 1].join("\n");
    let too_many_steps = failure(&scenario("", &steps));
    assert_eq!(positions(&too_many_steps), [at(4 + ScenarioLimits::STEPS, 5)]);
    assert_eq!(limits(&too_many_steps), [Some(ScenarioDiagnosticLimit::new(Kind::Steps, ScenarioLimits::STEPS))]);
    let variables: String = (0..=ScenarioLimits::VARIABLES).map(|index| format!("  V{index}: x\n")).collect();
    let too_many = failure(&scenario(&format!("vars:\n{variables}"), "  - go_home"));
    let limit = Some(ScenarioDiagnosticLimit::new(Kind::Variables, ScenarioLimits::VARIABLES));
    assert!(too_many.diagnostics.iter().any(|d| d.path == "vars" && d.limit == limit), "{too_many}");
}

#[test]
fn only_a_file_over_a_limit_is_too_large() {
    let failure = failure(&scenario("", "  - tap: { nope: 1 }"));
    assert!(!failure.diagnostics.is_empty());
    assert!(failure.diagnostics.iter().all(|d| d.code != Code::TooLarge && d.limit.is_none()));
}

#[test]
fn an_empty_or_blank_file_says_so_at_its_start() {
    for source in ["", "   \n\n", "# only a comment\n"] {
        assert_eq!(positions(&failure(source)), [at(1, 1)], "{source:?}");
    }
}

#[test]
fn a_plain_scalar_that_continues_on_the_next_line_is_text() {
    let scenario = read(
        "name: S\ndescription: Compare apples\n  *and* oranges\n  'tis fine\n  &also text\napp: a.b\nsteps:\n  \
         - tap: { query: Save }\n",
    );
    assert_eq!(scenario.description.as_deref(), Some("Compare apples *and* oranges 'tis fine &also text"));
}

#[test]
fn a_stray_quote_in_a_continuation_line_cannot_hide_an_alias() {
    let failure = failure("name: S\ndescription: foo\n  'tis\napp: a.b\nvars:\n  A: &a x\nsteps:\n  - go_home\n");
    assert_eq!(failure.diagnostics[0].position, at(6, 6));
}

#[test]
fn an_escaped_line_break_keeps_later_positions_right() {
    let failure = failure("name: \"abc \\\n  def\"\napp: a.b\nvars:\n  A: &a x\nsteps:\n  - go_home\n");
    assert_eq!(failure.diagnostics[0].position, at(5, 6));
}

#[test]
fn an_alias_cannot_hide_behind_a_flow_indicator() {
    for step in [
        "  - tap: { query: a, ? *x : b }",
        "  - tap: { \"query\":*x }",
        "  - tap: { [a]:*x }",
        "  - tap: [!t,*x]",
        "  - tap: [!<tag:yaml.org,2002:str>,*x]",
    ] {
        let failure = failure(&scenario("", step));
        assert!(failure.diagnostics.iter().any(|d| d.message.contains("aliases")), "{step}: {failure}");
    }
}

#[test]
fn a_unicode_line_separator_is_refused_at_its_position() {
    for separator in ['\u{85}', '\u{2028}', '\u{2029}'] {
        let failure = failure(&format!("name: S # note{separator}*a\napp: a.b\nsteps:\n  - go_home\n"));
        assert_eq!(positions(&failure), [at(1, 15)]);
    }
}

#[test]
fn scenario_step_timeout_bounds_apply_at_validation_and_execution() {
    let source = |duration: &str| scenario("", &format!("  - tap: {{ query: Save }}\n    timeout: {duration}"));
    for (duration, expected) in [("1ms", 1), ("90s", 90_000), ("120s", 120_000), ("300s", 300_000), ("300000", 300_000)]
    {
        let steps = read(&source(duration)).decoded_steps(&BTreeMap::new()).unwrap();
        assert_eq!(steps[0].timeout_milliseconds, Some(expected));
    }
    for duration in ["0ms", "300001", "300.001s", "301s", "5m"] {
        let error = failure(&source(duration));
        assert_eq!(error.diagnostics[0].path, "steps[0].timeout");
        assert_eq!(error.diagnostics[0].message, "timeout is a duration from 1ms to 300s, like 500ms or 5s.");
    }
}
