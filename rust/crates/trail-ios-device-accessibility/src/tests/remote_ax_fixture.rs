//! Raw DTX frames recorded from an iPhone.

use std::path::PathBuf;

use serde_json::Value;

pub struct Entry {
    pub direction: String,
    pub file: String,
    pub fragment: Option<u64>,
    pub fragments: Option<u64>,
}

pub struct RemoteAxFixture {
    entries: Vec<Entry>,
    directory: PathBuf,
}

impl RemoteAxFixture {
    pub fn settings_accessibility() -> Self {
        let directory = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("src/tests/fixtures/settings-accessibility");
        let index: Value = serde_json::from_slice(&std::fs::read(directory.join("index.json")).unwrap()).unwrap();
        let entries = index["frames"]
            .as_array()
            .unwrap()
            .iter()
            .map(|frame| Entry {
                direction: frame["dir"].as_str().unwrap().to_owned(),
                file: frame["file"].as_str().unwrap().to_owned(),
                fragment: frame["fragment"].as_u64(),
                fragments: frame["fragments"].as_u64(),
            })
            .collect();
        Self { entries, directory }
    }

    pub fn bytes(&self, entry: &Entry) -> Vec<u8> {
        std::fs::read(self.directory.join(&entry.file)).unwrap()
    }

    pub fn entries<'a>(&'a self, direction: &'a str) -> impl Iterator<Item = &'a Entry> {
        self.entries.iter().filter(move |entry| entry.direction == direction)
    }
}
