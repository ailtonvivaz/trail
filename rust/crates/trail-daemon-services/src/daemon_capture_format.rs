//! The fixed names and spellings of the `.trailcapture` package and of the ids the gallery and the
//! crash collection use.

use std::time::SystemTime;

use serde::Serialize;
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};

static LOG: Logger = Logger::new(Area::Daemon, "captures");

/// The `.trailcapture` package. `formatVersion` rises only when a change breaks the reader before
/// it; an additive change (a new optional field, a new timeline event) keeps it, and readers ignore
/// what they do not know. Every version ever written stays readable.
pub struct DaemonCaptureFormat;

impl DaemonCaptureFormat {
    pub const CURRENT: i64 = 1;
    pub const READABLE: std::ops::RangeInclusive<i64> = 1..=1;
    pub const PACKAGE_EXTENSION: &'static str = "trailcapture";
    pub const MANIFEST_FILENAME: &'static str = "manifest.json";
    pub const PREVIEW_FILE: &'static str = "QuickLook/Preview.png";
    /// A video's first picture in its frame, clean: what the app shows and copies. Its
    /// `Preview.png` is the card Quick Look shows (on white, with ▶ and its length).
    pub const POSTER_FILE: &'static str = "QuickLook/Poster.png";
    pub const THUMBNAIL_FILE: &'static str = "QuickLook/Thumbnail.png";
    pub const THUMBNAIL_LONG_SIDE: u32 = 512;
    /// How previews are drawn now; a package drawn by an older daemon is drawn again at start.
    pub const PREVIEW_REVISION: i64 = 4;
    pub const VIDEO_FOLDER: &'static str = "video";
    pub const FRAME_FOLDER: &'static str = "frame";

    /// The documents of a package and of the crash collection: indented, keys sorted, slashes as
    /// they are.
    pub(crate) fn encode(value: &impl Serialize) -> Result<Vec<u8>, serde_json::Error> {
        foundation_json::encode(value, Layout::Pretty, Slashes::Plain)
    }
}

/// A Capture id: a ULID (26 Crockford base-32 characters), sorting by creation time, free of locale
/// and time zone.
pub struct DaemonCaptureId;

const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const LENGTH: usize = 26;

impl DaemonCaptureId {
    pub fn make(date: SystemTime) -> String {
        let mut entropy = [0u8; 16];
        if let Err(error) = getrandom::fill(&mut entropy) {
            LOG.debug("Random bytes unavailable; using a UUID", &[("cause", LogValue::private(error))]);
            entropy = uuid::Uuid::new_v4().into_bytes();
        }
        Self::make_with(date, entropy)
    }

    /// The id of `date` whose random part comes from `entropy`, one byte per character.
    pub fn make_with(date: SystemTime, entropy: [u8; 16]) -> String {
        let milliseconds = ((crate::dates::unix_seconds(date) * 1000.0).max(0.0) as u64) & 0xFFFF_FFFF_FFFF;
        let time = (0..10).rev().map(|index| (milliseconds >> (index * 5)) & 31);
        let random = entropy.iter().map(|byte| u64::from(*byte) & 31);
        time.chain(random).map(|value| char::from(ALPHABET[value as usize])).collect()
    }

    /// Only an id this store makes: an id never reaches outside the gallery.
    pub fn is_valid(text: &str) -> bool {
        text.len() == LENGTH && text.bytes().all(|byte| ALPHABET.contains(&byte))
    }
}
