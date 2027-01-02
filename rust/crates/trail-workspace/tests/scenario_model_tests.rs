//! The canonical form, the schema, the Run's values and Run ids.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::PathBuf;

use serde_json::{Value, json};
use trail_base::TrailErrorCode;
use trail_tool_calls::ToolCallDecoder;
use trail_workspace::{
    Scenario, ScenarioEnvironment, ScenarioParser, ScenarioRunStore, ScenarioSchema, ScenarioWriter,
};

fn read(source: &str) -> Scenario {
    ScenarioParser::parse(source).unwrap_or_else(|failure| panic!("{failure}"))
}

#[test]
fn the_instance_example_runs_the_same_two_steps_on_either_platform() {
    let scenario = read(include_str!("fixtures/valid/example-instance.trail"));
    assert_eq!(scenario.steps.len(), 2);
    assert_eq!(read(&ScenarioWriter::yaml(&scenario)), scenario);
}

#[test]
fn model_to_yaml_to_model_is_stable_for_every_valid_file() {
    let directory = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/valid");
    let mut tools = BTreeSet::new();
    for entry in fs::read_dir(directory).unwrap() {
        let path = entry.unwrap().path();
        let original = read(&fs::read_to_string(&path).unwrap());
        let yaml = ScenarioWriter::yaml(&original);
        let reparsed = ScenarioParser::parse(&yaml)
            .unwrap_or_else(|failure| panic!("{path:?} canonical form does not parse: {failure}\n{yaml}"));
        assert_eq!(reparsed, original, "{path:?}\n{yaml}");
        // Canonical is a fixed point.
        assert_eq!(ScenarioWriter::yaml(&reparsed), yaml);
        tools.extend(original.steps.iter().map(|step| step.tool.clone()));
    }
    assert_eq!(tools, ToolCallDecoder::tool_names().map(str::to_owned).collect());
}

#[test]
fn the_canonical_form_puts_the_tool_first_sorts_arguments_and_quotes_typed_looking_text() {
    let scenario = read(concat!(
        "name: S\napp: a.b\nvars:\n  NAME: Ada\n  TOKEN: { secret: true }\nsteps:\n  - title: Save\n",
        "    tap: { query: { role: button, label: Salvar } }\n  - tap: { query: \"no\" }\n  - go_back: {}\n",
        "  - go_home\n",
    ));
    assert_eq!(
        ScenarioWriter::yaml(&scenario),
        concat!(
            "# yaml-language-server: $schema=trail-scenario.schema.json\n",
            "name: S\napp: a.b\nvars:\n  NAME: Ada\n  TOKEN: {secret: true}\nsteps:\n",
            "- tap: {query: {label: Salvar, role: button}}\n  title: Save\n",
            "- tap: {query: \"no\"}\n- go_back\n- go_home\n",
        )
    );
}

#[test]
fn text_is_quoted_as_the_file_needs_it() {
    let scenario = read(concat!(
        "name: \"a: b\"\ndescription: \"two\\nlines\"\napp: a.b\nsteps:\n",
        "  - open_url: { url: \"myapp://search?q=${QUERY}\" }\n",
        "  - type_text: { text: \"it's #1 😀\" }\n",
        "vars:\n  QUERY: x\n",
    ));
    let yaml = ScenarioWriter::yaml(&scenario);
    for line in [
        "name: 'a: b'\n",
        "description: 'two\n\n  lines'\n",
        "- open_url: {url: 'myapp://search?q=${QUERY}'}\n",
        "- type_text: {text: \"it's #1 \\U0001F600\"}\n",
    ] {
        assert!(yaml.contains(line), "{line:?} not in\n{yaml}");
    }
    assert_eq!(read(&yaml), scenario);
}

#[test]
fn run_ids_are_canonical_lowercase_uuids_and_never_a_path() {
    let id = "11111111-2222-4333-8444-55555555555a";
    assert!(ScenarioRunStore::is_valid_run_id(id));
    assert!(!ScenarioRunStore::is_valid_run_id("../../etc"));
    assert!(!ScenarioRunStore::is_valid_run_id(&id.to_uppercase()));
    let refused = ScenarioRunStore::new(std::env::temp_dir()).read("../x").unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
}

#[test]
fn the_schema_has_one_closed_step_branch_per_tool_with_its_argument_keys() {
    let document = ScenarioSchema::document();
    assert_eq!(document["$defs"]["duration"]["oneOf"][1], json!({"type": "integer", "minimum": 1, "maximum": 300000}));
    assert_eq!(document["additionalProperties"], false);
    assert_eq!(document["required"], json!(["name", "app", "steps"]));
    let branches = document["properties"]["steps"]["items"]["oneOf"].as_array().unwrap();
    let tools: Vec<&str> = ToolCallDecoder::tool_names().collect();
    assert_eq!(branches.len(), tools.len() + 1);
    let bare = branches.last().unwrap()["enum"].as_array().unwrap();
    assert!(bare.contains(&"go_home".into()));
    assert!(bare.contains(&"launch_app".into()));
    assert!(!bare.contains(&"tap".into()));
    for (tool, branch) in tools.iter().zip(branches) {
        assert_eq!(branch["required"], json!([tool]));
        let keys: BTreeSet<&str> =
            branch["properties"][tool]["properties"].as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(Some(keys), ToolCallDecoder::argument_keys(tool), "{tool}");
    }
    let json = ScenarioSchema::json();
    assert!(json.contains("\"secureTextField\""));
    assert_eq!(serde_json::from_str::<Value>(&json).unwrap(), document);
}

fn environment_scenario() -> Scenario {
    read(concat!(
        "name: Env\napp: a.b\nvars:\n  EMAIL: Ada\n  PASSWORD: { secret: true }\nsteps:\n",
        "  - fill: { query: Email, text: \"${EMAIL}\" }\n  - fill: { query: Password, text: \"${PASSWORD}\" }\n",
    ))
}

fn provided(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(name, value)| ((*name).to_owned(), (*value).to_owned())).collect()
}

#[test]
fn provided_values_win_over_defaults_and_secrets_go_to_the_mask() {
    let values = provided(&[("PASSWORD", "hunter2"), ("EMAIL", "Grace")]);
    let environment = ScenarioEnvironment::new(&environment_scenario(), &values).unwrap();
    assert_eq!(environment.values, values);
    assert_eq!(environment.mask.apply("typed hunter2 into password"), "typed •••• into password");
    assert!(!environment.mask.reveals("Grace"));
}

#[test]
fn a_variable_without_a_default_needs_a_value_and_an_undeclared_name_is_refused() {
    let scenario = environment_scenario();
    for values in [provided(&[]), provided(&[("PASSWORD", "p"), ("OTHER", "x")])] {
        let refused = ScenarioEnvironment::new(&scenario, &values).unwrap_err();
        assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    }
}
