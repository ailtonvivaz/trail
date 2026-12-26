//! The parsed form of command lines.

#[macro_use]
mod support;

use support::parsed;

fn command(arguments: &[&str]) -> String {
    parsed(arguments).unwrap_or_else(|exit| panic!("{arguments:?} was refused: {}", exit.stderr))
}

#[test]
fn biometrics_exposes_one_command_per_operation() {
    let prompt = command(&["biometrics", "prompt", "--device", "ios:one", "--json"]);
    assert!(prompt.contains("Prompt"));
    assert!(prompt.contains("device: Some(\"ios:one\")"));
    assert!(prompt.contains("json: true"));
    for (operation, name) in
        [("enrollment", "Enrollment"), ("enroll", "Enroll"), ("unenroll", "Unenroll"), ("match", "Match")]
    {
        assert!(command(&["biometrics", operation]).contains(name), "{operation}");
    }
    assert!(command(&["biometrics", "non-match"]).contains("NonMatch"));
}

#[test]
fn clipboard_takes_a_device_json_and_standard_input() {
    let read = command(&["clipboard", "read", "--device", "ios:one", "--json"]);
    assert!(read.contains("device: Some(\"ios:one\")"));
    assert!(read.contains("json: true"));

    let write = command(&["clipboard", "write", "olá 日本 🎉", "--device", "ios:one"]);
    assert!(write.contains("olá 日本 🎉"));
    assert!(write.contains("stdin: false"));

    let from_input = command(&["clipboard", "write", "--stdin", "--json"]);
    assert!(from_input.contains("text: None"));
    assert!(from_input.contains("stdin: true"));
    assert!(from_input.contains("json: true"));
}
