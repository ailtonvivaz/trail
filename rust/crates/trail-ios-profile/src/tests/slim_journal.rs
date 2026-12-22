use std::collections::BTreeMap;

use time::OffsetDateTime;

use super::support::*;
use crate::{SimulatorOverrideMutation, SimulatorOverrideStore, SlimJournal, SlimJournalEntry};

fn entry(udid: &str, labels: &[&str]) -> SlimJournalEntry {
    let mutation = SimulatorOverrideMutation { disabled_labels: strings(labels), previous_values: BTreeMap::new() };
    SlimJournalEntry::new(udid, "24B114", mutation)
}

#[test]
fn a_journal_starts_empty() {
    let directory = tempfile::tempdir().unwrap();

    assert!(SlimJournal::new(directory.path()).entries().is_empty());
}

#[test]
fn what_is_about_to_be_written_survives_a_restart() {
    let directory = tempfile::tempdir().unwrap();
    let mut recorded = entry("SIM-A", &["com.apple.apsd"]);
    recorded.mutation.previous_values.insert("com.apple.apsd".to_owned(), false);
    recorded.recorded_at = OffsetDateTime::from_unix_timestamp(1_790_000_000).unwrap();
    SlimJournal::new(directory.path()).record(recorded.clone()).unwrap();

    let reopened = SlimJournal::new(directory.path()).entries();

    assert_eq!(reopened, vec![recorded]);
    let text = std::fs::read_to_string(SlimJournal::new(directory.path()).file()).unwrap();
    assert!(text.contains("\"2026-09-21T14:13:20Z\""), "{text}");
}

#[test]
fn a_second_slim_boot_of_a_device_replaces_the_first_entry() {
    let directory = tempfile::tempdir().unwrap();
    let journal = SlimJournal::new(directory.path());
    journal.record(entry("SIM-A", &["com.apple.apsd"])).unwrap();
    journal.record(entry("SIM-A", &["com.apple.triald"])).unwrap();

    assert_eq!(journal.entries().len(), 1);
    assert_eq!(journal.entry("SIM-A").unwrap().mutation.disabled_labels, strings(&["com.apple.triald"]));
}

#[test]
fn devices_are_journaled_apart() {
    let directory = tempfile::tempdir().unwrap();
    let journal = SlimJournal::new(directory.path());
    for udid in ["SIM-A", "SIM-B"] {
        journal.record(entry(udid, &["com.apple.apsd"])).unwrap();
    }

    journal.clear("SIM-A").unwrap();

    let udids: Vec<_> = journal.entries().into_iter().map(|entry| entry.udid).collect();
    assert_eq!(udids, strings(&["SIM-B"]));
}

#[test]
fn clearing_an_absent_device_writes_nothing() {
    let directory = tempfile::tempdir().unwrap();
    let journal = SlimJournal::new(directory.path());

    journal.clear("SIM-A").unwrap();

    assert!(!journal.file().exists());
}

#[test]
fn an_unreadable_journal_reads_as_empty() {
    let directory = tempfile::tempdir().unwrap();
    let journal = SlimJournal::new(directory.path());
    std::fs::write(journal.file(), "not json").unwrap();

    assert!(journal.entries().is_empty());
}

#[test]
fn a_recorded_mutation_is_what_puts_the_store_back() {
    let directory = tempfile::tempdir().unwrap();
    let store = SimulatorOverrideStore::with_root("SIM-A", directory.path());
    let journal = SlimJournal::new(directory.path());

    let planned = store.plan(["com.apple.apsd", "com.apple.triald"]).unwrap();
    journal.record(SlimJournalEntry::new("SIM-A", "24B114", planned.clone())).unwrap();
    store.apply(&planned).unwrap();

    let recovered = SlimJournal::new(directory.path()).entry("SIM-A").unwrap();
    assert!(store.revert(&recovered.mutation).unwrap());
    assert!(store.read().unwrap().is_empty());
}

#[test]
fn an_entry_whose_store_write_never_happened_undoes_cleanly() {
    let directory = tempfile::tempdir().unwrap();
    let store = SimulatorOverrideStore::with_root("SIM-A", directory.path());
    let journal = SlimJournal::new(directory.path());

    let planned = store.plan(["com.apple.apsd"]).unwrap();
    journal.record(SlimJournalEntry::new("SIM-A", "24B114", planned)).unwrap();

    let recovered = journal.entry("SIM-A").unwrap();
    assert!(!store.revert(&recovered.mutation).unwrap());
    assert!(store.read().unwrap().is_empty());
}
