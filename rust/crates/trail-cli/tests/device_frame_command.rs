//! `trail devices frame`.

#[macro_use]
mod support;

use support::parsed;

fn line(arguments: &[&str]) -> String {
    parsed(arguments).unwrap_or_else(|exit| panic!("{arguments:?}: {}{}", exit.stdout, exit.stderr))
}

#[test]
fn frame_has_diagnose_by_default_and_repair_which_writes_only_with_apply() {
    assert!(line(&["devices", "frame"]).starts_with("DeviceFrameDiagnoseCommand {"));
    let repair = line(&["devices", "frame", "repair", "--device", "a"]);
    assert!(repair.starts_with("DeviceFrameRepairCommand {"), "{repair}");
    assert!(repair.contains("apply: false"), "{repair}");
    let applied = line(&["devices", "frame", "repair", "--apply", "--json"]);
    assert!(applied.starts_with("DeviceFrameRepairCommand {"), "{applied}");
    assert!(applied.contains("apply: true") && applied.contains("json: true"), "{applied}");
}
