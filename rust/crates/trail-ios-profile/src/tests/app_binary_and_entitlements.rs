use plist::Value;

use super::support::*;
use crate::{MachOReader, SimulatorAppEntitlements};

#[test]
fn get_task_allow_is_a_debug_build_and_applinks_hosts_are_the_link_domains() {
    let domains = [
        "applinks:app.example.com",
        "webcredentials:app.example.com",
        "applinks:go.example.com?mode=developer",
        "applinks:app.example.com?mode=developer",
    ]
    .map(Value::from);
    let list = dictionary([
        ("get-task-allow", true.into()),
        ("com.apple.developer.associated-domains", Value::Array(domains.to_vec())),
    ]);

    let entitlements = SimulatorAppEntitlements::from_property_list(list.as_dictionary().unwrap());

    assert_eq!(entitlements.debuggable, Some(true));
    assert_eq!(entitlements.link_domains, strings(&["app.example.com", "go.example.com"]));
    assert_eq!(SimulatorAppEntitlements::from_property_list(&plist::Dictionary::new()).debuggable, Some(false));
}

#[test]
fn a_file_that_is_not_a_mach_o_claims_no_build_type() {
    let directory = tempfile::tempdir().unwrap();
    let bundle = directory.path().join("App.app");
    write_plist(&bundle.join("Info.plist"), dictionary([("CFBundleExecutable", "App".into())]));
    std::fs::write(bundle.join("App"), "").unwrap();
    // A stale debug dylib on disk is never evidence.
    std::fs::write(bundle.join("App.debug.dylib"), "").unwrap();

    assert_eq!(SimulatorAppEntitlements::read(&bundle).debuggable, None);
}

#[test]
fn linked_libraries_come_from_the_load_commands() {
    let data = std::fs::read("/bin/ls").unwrap();

    assert!(MachOReader::linked_libraries(&data).iter().any(|name| name.starts_with("/usr/lib/libSystem")));
}

#[test]
fn a_section_is_found_in_a_universal_binary() {
    let data = std::fs::read("/bin/ls").unwrap();

    assert!(!MachOReader::section("__TEXT", "__text", &data).unwrap().is_empty());
    assert_eq!(MachOReader::section("__TEXT", "__entitlements", &data), None);
}

#[test]
fn a_hostile_mach_o_answers_nothing() {
    // A thin header claiming many commands with an absurd size.
    let mut thin = 0xFEED_FACFu32.to_le_bytes().to_vec();
    thin.extend([0; 12]);
    thin.extend(1_000_000u32.to_le_bytes());
    thin.extend([0; 12]);
    thin.extend(0x19u32.to_le_bytes());
    thin.extend(u32::MAX.to_le_bytes());
    // A universal header whose 64-bit slice offset and size overflow.
    let mut fat = 0xCAFE_BABFu32.to_be_bytes().to_vec();
    fat.extend(1u32.to_be_bytes());
    fat.extend(0x0100_000Cu32.to_be_bytes());
    fat.extend([0; 4]);
    fat.extend(u64::MAX.to_be_bytes());
    fat.extend(u64::MAX.to_be_bytes());
    fat.extend([0; 8]);

    for sample in [Vec::new(), vec![0xCF], thin, fat] {
        assert_eq!(MachOReader::section("__TEXT", "__entitlements", &sample), None);
    }
}
