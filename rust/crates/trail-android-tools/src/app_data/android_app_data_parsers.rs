//! Source tokens, text bounds and the SharedPreferences XML.

use std::collections::{BTreeMap, HashMap};

use quick_xml::events::{BytesStart, Event};
use quick_xml::{Reader, XmlVersion};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{AppDataEntry, AppDataLimits};

use crate::text::{is_newline, utf8_prefix};

fn is_safe_source_character(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | ' ')
}

pub struct AndroidAppDataSourceToken;

impl AndroidAppDataSourceToken {
    pub fn validate(source_id: &str) -> TrailResult<()> {
        let valid = !source_id.is_empty()
            && !source_id.starts_with('/')
            && source_id == source_id.trim()
            && source_id.len() <= AppDataLimits::MAXIMUM_SOURCE_ID_BYTES
            && source_id.split('/').all(|segment| {
                !segment.is_empty()
                    && segment != "."
                    && segment != ".."
                    && segment.chars().all(is_safe_source_character)
            });
        if valid {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::InvalidArgument, "The Android App Data source token is invalid.")
            .detail("field", "sourceId"))
    }

    pub fn validate_application_id(application_id: &str) -> TrailResult<()> {
        let valid = !application_id.is_empty()
            && application_id.len() <= 255
            && application_id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'));
        if valid {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::InvalidArgument, "The Android App Data application ID is invalid.")
            .detail("field", "applicationId"))
    }

    pub fn safe_remote_names(block: &str) -> Vec<String> {
        block
            .split(is_newline)
            .map(str::trim)
            .filter(|name| {
                !name.is_empty()
                    && *name != "."
                    && *name != ".."
                    && name.len() <= AppDataLimits::MAXIMUM_NAME_BYTES
                    && name.chars().all(is_safe_source_character)
            })
            .map(str::to_owned)
            .collect()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AndroidAppDataSourceReference {
    SharedPreferences,
    AsyncStorage,
    Database { file_name: String },
    Mmkv { file_name: String },
}

impl AndroidAppDataSourceReference {
    pub fn parse(source_id: &str) -> TrailResult<Self> {
        AndroidAppDataSourceToken::validate(source_id)?;
        let unknown = || {
            TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The requested Android App Data source is not provider-issued.",
            )
            .detail("reason", "not_listed")
            .detail("sourceId", source_id)
        };
        match source_id {
            "shared_prefs" => return Ok(Self::SharedPreferences),
            "databases/RKStorage" => return Ok(Self::AsyncStorage),
            _ => {}
        }
        match source_id.split('/').collect::<Vec<_>>()[..] {
            ["databases", name] if !["-wal", "-shm", "-journal"].iter().any(|suffix| name.ends_with(suffix)) => {
                Ok(Self::Database { file_name: name.to_owned() })
            }
            ["files", "mmkv", name] if !name.starts_with('.') && !name.ends_with(".crc") => {
                Ok(Self::Mmkv { file_name: name.to_owned() })
            }
            _ => Err(unknown()),
        }
    }
}

pub struct AndroidAppDataTextLimit;

impl AndroidAppDataTextLimit {
    /// `value` cut to a cell's size, with an ellipsis; whether it was cut.
    pub fn truncate(value: &str) -> (String, bool) {
        if value.len() <= AppDataLimits::MAXIMUM_CELL_BYTES {
            return (value.to_owned(), false);
        }
        let limit = AppDataLimits::MAXIMUM_CELL_BYTES - "…".len();
        let prefix = utf8_prefix(value.as_bytes(), limit).unwrap_or("");
        (format!("{prefix}…"), true)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidSharedPreferences {
    pub entries: Vec<AppDataEntry>,
    pub truncated: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MalformedSharedPreferences;

pub struct AndroidSharedPreferencesParser;

#[derive(Default)]
struct Preferences {
    values: BTreeMap<String, AppDataEntry>,
    truncated: bool,
    /// The `<string>` being read: its key, text so far and whether the text was already cut.
    string: Option<(String, String, bool)>,
}

impl Preferences {
    fn add(&mut self, key: &str, value: &str, value_type: &str, already_truncated: bool) {
        let room = self.values.contains_key(key) || self.values.len() < AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP;
        if key.len() > AppDataLimits::MAXIMUM_NAME_BYTES || !room {
            self.truncated = true;
            return;
        }
        let (value, cut) = AndroidAppDataTextLimit::truncate(value);
        let truncated = cut || already_truncated;
        let entry = AppDataEntry { key: key.to_owned(), value, value_type: Some(value_type.to_owned()), truncated };
        self.values.insert(key.to_owned(), entry);
        self.truncated |= truncated;
    }

    fn start(&mut self, element: &BytesStart<'_>) -> Result<(), MalformedSharedPreferences> {
        let mut attributes: HashMap<Vec<u8>, String> = HashMap::new();
        for attribute in element.attributes() {
            let attribute = attribute.map_err(|_| MalformedSharedPreferences)?;
            let value = attribute.normalized_value(XmlVersion::Implicit1_0).map_err(|_| MalformedSharedPreferences)?;
            attributes.insert(attribute.key.as_ref().to_vec(), value.into_owned());
        }
        let Some(key) = attributes.get(b"name".as_slice()) else { return Ok(()) };
        let name = element.name();
        match name.as_ref() {
            b"string" => self.string = Some((key.clone(), String::new(), false)),
            b"int" | b"long" | b"float" | b"boolean" => {
                if let Some(value) = attributes.get(b"value".as_slice()) {
                    let value_type = String::from_utf8_lossy(name.as_ref()).into_owned();
                    self.add(key, value, &value_type, false);
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn characters(&mut self, text: &str) {
        if let Some((_, value, truncated)) = self.string.as_mut()
            && !*truncated
        {
            value.push_str(text);
            (*value, *truncated) = AndroidAppDataTextLimit::truncate(value);
        }
    }

    fn end(&mut self, name: &[u8]) {
        if name == b"string"
            && let Some((key, value, truncated)) = self.string.take()
        {
            self.add(&key, &value, "string", truncated);
        }
    }
}

impl AndroidSharedPreferencesParser {
    pub fn parse(data: &[u8]) -> Result<AndroidSharedPreferences, MalformedSharedPreferences> {
        // No document type or entity declarations: an app's file is untrusted.
        let contains = |needle: &[u8]| data.windows(needle.len()).any(|window| window == needle);
        if contains(b"<!DOCTYPE") || contains(b"<!ENTITY") {
            return Err(MalformedSharedPreferences);
        }
        let text = std::str::from_utf8(data).map_err(|_| MalformedSharedPreferences)?;
        let mut reader = Reader::from_str(text);
        let mut preferences = Preferences::default();
        let mut open = 0_usize;
        let mut roots = 0_usize;
        loop {
            match reader.read_event().map_err(|_| MalformedSharedPreferences)? {
                Event::Start(element) => {
                    roots += usize::from(open == 0);
                    open += 1;
                    preferences.start(&element)?;
                }
                Event::Empty(element) => {
                    roots += usize::from(open == 0);
                    preferences.start(&element)?;
                    preferences.end(element.name().as_ref());
                }
                Event::End(element) => {
                    open = open.checked_sub(1).ok_or(MalformedSharedPreferences)?;
                    preferences.end(element.name().as_ref());
                }
                Event::Text(text) => {
                    let text = text.decode().map_err(|_| MalformedSharedPreferences)?;
                    if open == 0 && !text.trim().is_empty() {
                        return Err(MalformedSharedPreferences);
                    }
                    preferences.characters(&text);
                }
                Event::CData(data) => {
                    preferences.characters(&data.decode().map_err(|_| MalformedSharedPreferences)?);
                }
                Event::GeneralRef(reference) => {
                    let name = reference.decode().map_err(|_| MalformedSharedPreferences)?;
                    let resolved = quick_xml::escape::unescape(&format!("&{name};"))
                        .map_err(|_| MalformedSharedPreferences)?
                        .into_owned();
                    preferences.characters(&resolved);
                }
                Event::Eof => break,
                _ => {}
            }
        }
        if open != 0 || roots != 1 {
            return Err(MalformedSharedPreferences);
        }
        Ok(AndroidSharedPreferences {
            entries: preferences.values.into_values().collect(),
            truncated: preferences.truncated,
        })
    }
}
