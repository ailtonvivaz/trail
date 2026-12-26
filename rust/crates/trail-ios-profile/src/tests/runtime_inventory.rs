use std::path::PathBuf;

use super::support::*;
use crate::{RuntimeLaunchdInventory, RuntimeLaunchdInventoryCache, SimulatorRuntimeCatalogParser};

struct RuntimeRoot {
    directory: tempfile::TempDir,
}

impl RuntimeRoot {
    fn new() -> Self {
        let root = Self { directory: tempfile::tempdir().unwrap() };
        for directory in RuntimeLaunchdInventory::JOB_DIRECTORIES {
            std::fs::create_dir_all(root.jobs(directory)).unwrap();
        }
        root
    }

    fn jobs(&self, directory: &str) -> PathBuf {
        self.directory.path().join("System/Library").join(directory)
    }

    fn write_job(&self, directory: &str, file: &str, label: &str) {
        let value = dictionary([("Label", label.into())]);
        write_plist(&self.jobs(directory).join(file), value);
    }

    fn scan(&self) -> RuntimeLaunchdInventory {
        RuntimeLaunchdInventory::scan(self.directory.path(), "24B114").unwrap()
    }

    fn path(&self, directory: &str, file: &str) -> String {
        self.jobs(directory).join(file).to_string_lossy().into_owned()
    }
}

#[test]
fn a_jobs_label_comes_from_the_plist() {
    let root = RuntimeRoot::new();
    root.write_job("LaunchDaemons", "com.apple.nanoprefsyncd.plist", "com.apple.nanoprefsyncd.2");

    let inventory = root.scan();

    assert_eq!(inventory.labels(), set(&["com.apple.nanoprefsyncd.2"]));
    assert_eq!(
        inventory.job("com.apple.nanoprefsyncd.2").unwrap().plist_path,
        root.path("LaunchDaemons", "com.apple.nanoprefsyncd.plist")
    );
}

#[test]
fn daemons_agents_and_angels_are_all_inventoried() {
    let root = RuntimeRoot::new();
    root.write_job("LaunchDaemons", "com.apple.apsd.plist", "com.apple.apsd");
    root.write_job("LaunchAgents", "com.apple.akd.plist", "com.apple.akd");
    root.write_job("LaunchAngels", "com.apple.PosterBoard.plist", "com.apple.PosterBoard");

    let inventory = root.scan();

    assert_eq!(inventory.labels(), set(&["com.apple.apsd", "com.apple.akd", "com.apple.PosterBoard"]));
    let poster = inventory.job("com.apple.PosterBoard").unwrap();
    assert_eq!(poster.plist_path, root.path("LaunchAngels", "com.apple.PosterBoard.plist"));
    assert_eq!(poster.directory, "LaunchAngels");
}

#[test]
fn two_files_with_one_label_resolve_to_the_file_named_after_it() {
    let root = RuntimeRoot::new();
    root.write_job("LaunchDaemons", "com.apple.systemstatusd-nonui.plist", "com.apple.systemstatusd");
    root.write_job("LaunchDaemons", "com.apple.systemstatusd.plist", "com.apple.systemstatusd");

    let inventory = root.scan();

    assert_eq!(inventory.job("com.apple.systemstatusd").unwrap().file_name(), "com.apple.systemstatusd.plist");
}

#[test]
fn an_unreadable_plist_costs_only_its_own_label() {
    let root = RuntimeRoot::new();
    root.write_job("LaunchDaemons", "com.apple.apsd.plist", "com.apple.apsd");
    std::fs::write(root.jobs("LaunchDaemons").join("com.apple.broken.plist"), "not a plist").unwrap();

    assert_eq!(root.scan().labels(), set(&["com.apple.apsd"]));
}

#[test]
fn paths_come_back_only_for_labels_the_runtime_has() {
    let root = RuntimeRoot::new();
    root.write_job("LaunchDaemons", "com.apple.apsd.plist", "com.apple.apsd");

    let inventory = root.scan();

    assert_eq!(
        inventory.plist_paths(["com.apple.apsd", "com.apple.nope"]),
        vec![root.path("LaunchDaemons", "com.apple.apsd.plist")]
    );
    assert!(inventory.jobs(["com.apple.nope"]).is_empty());
}

#[test]
fn a_directory_that_is_not_a_runtime_root_fails() {
    let directory = tempfile::tempdir().unwrap();

    assert!(RuntimeLaunchdInventory::scan(directory.path(), "24B114").is_err());
}

#[test]
fn the_cache_scans_a_runtime_build_once() {
    let root = RuntimeRoot::new();
    root.write_job("LaunchDaemons", "com.apple.apsd.plist", "com.apple.apsd");
    let cache = RuntimeLaunchdInventoryCache::default();

    let first = cache.inventory("24B114", root.directory.path()).unwrap();
    root.write_job("LaunchDaemons", "com.apple.akd.plist", "com.apple.akd");
    let second = cache.inventory("24B114", root.directory.path()).unwrap();

    assert_eq!(first, second);
    assert_eq!(second.labels(), set(&["com.apple.apsd"]));
}

#[test]
fn simctl_runtimes_parse_into_identifier_build_and_root() {
    let json = r#"{"runtimes": [
      {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
       "buildversion": "24B114", "version": "27.2", "isAvailable": true,
       "runtimeRoot": "/mnt/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot"},
      {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-5",
       "buildversion": "23F1", "version": "26.5", "isAvailable": false,
       "runtimeRoot": "/mnt/old/RuntimeRoot"},
      {"identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-27-0",
       "buildversion": "24B1", "version": "27.0", "isAvailable": true}
    ]}"#;

    let runtimes = SimulatorRuntimeCatalogParser::parse(json.as_bytes()).unwrap();

    assert_eq!(runtimes.len(), 1);
    assert_eq!(runtimes[0].build, "24B114");
    assert_eq!(runtimes[0].root, PathBuf::from("/mnt/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot"));
}

#[test]
fn output_that_is_not_a_runtime_list_fails() {
    assert!(SimulatorRuntimeCatalogParser::parse(b"nope").is_err());
}
