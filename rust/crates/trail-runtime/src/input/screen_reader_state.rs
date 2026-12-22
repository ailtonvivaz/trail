//! The screen reader a device ships: VoiceOver on iOS, TalkBack on Android.
//!
//! Product surfaces that face a person name the reader itself; the contract stays generic
//! (`screenReader`) and carries the reader here.

use std::sync::OnceLock;

use async_trait::async_trait;
use trail_base::{RuntimeIdGenerator, TrailError, TrailErrorCode, UuidRuntimeIdGenerator};

pub use trail_api::{ScreenReaderExpectation, ScreenReaderKind, ScreenReaderVariant};

use crate::session::DeviceSessionConnection;

/// Whether the device's screen reader is on. Carried as metadata by the device list, the
/// Perception snapshot and every input and scroll receipt, so an agent never finds it out by
/// trying.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScreenReaderState {
    pub enabled: bool,
    pub reader: ScreenReaderKind,
    /// Which build of the reader: the one that is on, or, while off, the one turning it on would
    /// use. `None` where the platform has only one (VoiceOver).
    pub variant: Option<ScreenReaderVariant>,
    /// Every build of the reader the device has, from Trail's explicit list. `None` where the
    /// platform has only one.
    pub installed_variants: Option<Vec<ScreenReaderVariant>>,
    /// `false` only where the reader is on but the host's touches reach the app, not the reader (a
    /// physical iPhone on iOS 26). `None` everywhere else: there a touch goes through the reader.
    pub touch_reaches_reader: Option<bool>,
}

impl ScreenReaderState {
    pub fn new(enabled: bool, reader: ScreenReaderKind) -> Self {
        Self {
            enabled,
            reader,
            variant: None,
            installed_variants: None,
            touch_reaches_reader: None,
        }
    }
}

/// Platform capability of a Session whose platform has a screen reader.
///
/// The read must be cheap (a cached or host-local observation): it runs before every input and
/// scroll. A platform without a reader does not implement it; a device of the platform without one
/// (an Android image without TalkBack) answers `None`.
#[async_trait]
pub trait ScreenReaderStateConnection: DeviceSessionConnection {
    async fn screen_reader_state(&self) -> Result<Option<ScreenReaderState>, TrailError>;
}

/// What a single action declares about the reader. A different state fails with
/// `screen_reader_state_mismatch` before anything runs; Trail never turns the reader on or off by
/// itself.
pub trait ScreenReaderExpectationExt {
    fn enabled(self) -> bool;
    /// Fails with `screen_reader_state_mismatch` when `state` is not what this expectation asks.
    /// No state = the device has no screen reader, which reads as off.
    fn check(self, state: Option<&ScreenReaderState>) -> Result<(), TrailError>;
}

impl ScreenReaderExpectationExt for ScreenReaderExpectation {
    fn enabled(self) -> bool {
        self == Self::On
    }

    fn check(self, state: Option<&ScreenReaderState>) -> Result<(), TrailError> {
        let enabled = state.is_some_and(|s| s.enabled);
        if enabled == self.enabled() {
            return Ok(());
        }
        let message = if enabled {
            "The screen reader is on and the action expects it off. Nothing ran. Turn it off with \
             `trail screen-reader off` (MCP: set_screen_reader) or drop the expectation."
        } else if state.is_none() {
            "This device has no screen reader and the action expects it on. Nothing ran."
        } else {
            "The screen reader is off and the action expects it on. Nothing ran. Turn it on with \
             `trail screen-reader on` (MCP: set_screen_reader) or drop the expectation."
        };
        let mut error = TrailError::new(TrailErrorCode::ScreenReaderStateMismatch, message)
            .detail("expected", self.as_str())
            .detail("actual", if enabled { "on" } else { "off" });
        if let Some(state) = state {
            error = error.detail("reader", state.reader.as_str());
        }
        Err(error)
    }
}

/// This daemon process, as the owner of a screen reader restore record: a record of another owner
/// is a daemon that died with the reader on, restored on the next acquisition.
pub fn screen_reader_restore_owner() -> &'static str {
    static OWNER: OnceLock<String> = OnceLock::new();
    OWNER.get_or_init(|| {
        let id = UuidRuntimeIdGenerator.make_id("owner");
        id.trim_start_matches("owner-").to_owned()
    })
}
