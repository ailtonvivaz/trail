//! What a log line may say.
//!
//! The whole privacy rule: a release log carries only Trail. A value is written out when its type
//! proves the text is Trail's own by construction (a number, a boolean, text written in the source,
//! a closed enum's name, an id Trail generates). Text that came from outside (a path, a URL, an
//! error's description, a tool's output, anything on screen) does not compile as public: it is
//! `<private>`, a hash or a checked id. A development build writes every value as it is.

use crate::hash;
use std::borrow::Cow;
use std::cell::Cell;
use std::error::Error;
use std::fmt::{self, Display};
use std::sync::OnceLock;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use trail_base::{DeviceId, TrailError, TrailErrorCode};

pub(crate) const REDACTION: &str = "<private>";

/// A value Trail may write out in a release log.
///
/// Implement it only for a type no instance of which can carry something of the user's.
pub trait LogSafe {
    fn log_text(&self) -> Cow<'static, str>;
}

macro_rules! displayed {
    ($($type:ty),*) => {$(
        impl LogSafe for $type {
            fn log_text(&self) -> Cow<'static, str> {
                Cow::Owned(self.to_string())
            }
        }
    )*};
}
displayed!(i8, i16, i32, i64, i128, isize, u8, u16, u32, u64, u128, usize, bool, uuid::Uuid);

macro_rules! debugged {
    ($($type:ty),*) => {$(
        impl LogSafe for $type {
            fn log_text(&self) -> Cow<'static, str> {
                Cow::Owned(format!("{self:?}"))
            }
        }
    )*};
}
// `{:?}` keeps the fraction of a whole float and the unit of a duration.
debugged!(f32, f64, Duration);

/// Text written in the source: nothing built at run time is `'static`. A closed enum goes through
/// its `as_str()`.
impl LogSafe for &'static str {
    fn log_text(&self) -> Cow<'static, str> {
        Cow::Borrowed(self)
    }
}

/// Seconds since 1970, with milliseconds.
impl LogSafe for SystemTime {
    fn log_text(&self) -> Cow<'static, str> {
        Cow::Owned(match self.duration_since(UNIX_EPOCH) {
            Ok(after) => format!("{:.3}", after.as_secs_f64()),
            Err(before) => format!("-{:.3}", before.duration().as_secs_f64()),
        })
    }
}

impl LogSafe for TrailErrorCode {
    fn log_text(&self) -> Cow<'static, str> {
        Cow::Borrowed(self.as_str())
    }
}

/// A device id is its namespace, which is Trail's, and the platform's identifier: a simulator's
/// identifier is random and written out; the name a user gave a virtual device is hashed.
impl LogSafe for DeviceId {
    fn log_text(&self) -> Cow<'static, str> {
        Cow::Owned(if reveals_private_values() { self.as_str().to_owned() } else { render_id(self.as_str()) })
    }
}

impl<T: LogSafe> LogSafe for Option<T> {
    fn log_text(&self) -> Cow<'static, str> {
        self.as_ref().map_or(Cow::Borrowed("nil"), LogSafe::log_text)
    }
}

impl<T: LogSafe> LogSafe for Vec<T> {
    fn log_text(&self) -> Cow<'static, str> {
        let values: Vec<Cow<'static, str>> = self.iter().map(LogSafe::log_text).collect();
        Cow::Owned(format!("[{}]", values.join(",")))
    }
}

thread_local! {
    static REVEALS_OVERRIDE: Cell<Option<bool>> = const { Cell::new(None) };
}

/// Whether values are written as they are: in a development build, so the developer can read
/// everything; never in a release build. `TRAIL_LOG_PRIVATE=0` gives a development build the
/// release behavior, `=1` the reverse. Fixed at launch.
pub fn reveals_private_values() -> bool {
    static BY_DEFAULT: OnceLock<bool> = OnceLock::new();
    REVEALS_OVERRIDE.get().unwrap_or_else(|| {
        *BY_DEFAULT.get_or_init(|| match std::env::var("TRAIL_LOG_PRIVATE").as_deref() {
            Ok("1") => true,
            Ok("0") => false,
            _ => cfg!(debug_assertions),
        })
    })
}

/// Runs `body` on this thread as a build that reveals private values, or one that does not: for
/// tests that check what either writes.
pub fn with_reveals<R>(reveals: bool, body: impl FnOnce() -> R) -> R {
    struct Restore(Option<bool>);
    impl Drop for Restore {
        fn drop(&mut self) {
            REVEALS_OVERRIDE.set(self.0);
        }
    }
    let _restore = Restore(REVEALS_OVERRIDE.replace(Some(reveals)));
    body()
}

/// The value of a named field of a log line, already hidden where it has to be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LogValue(Cow<'static, str>);

impl LogValue {
    /// A value that is Trail's own.
    pub fn public(value: impl LogSafe) -> Self {
        Self(value.log_text())
    }

    /// A value of the app under test or of the user: `<private>` in a release build.
    pub fn private(value: impl Display) -> Self {
        Self(if reveals_private_values() { Cow::Owned(value.to_string()) } else { Cow::Borrowed(REDACTION) })
    }

    /// A value of the user's that a reader needs to follow across lines (which app, which
    /// project): `<hash:xxxxxxxx>` in a release build.
    pub fn hash(value: impl Display) -> Self {
        let text = value.to_string();
        Self(Cow::Owned(if reveals_private_values() { text } else { hashed(&text) }))
    }

    /// An id held as text: written when it is one of Trail's id shapes, hashed otherwise.
    pub fn id(value: impl Display) -> Self {
        let text = value.to_string();
        Self(Cow::Owned(if reveals_private_values() { text } else { render_id(&text) }))
    }

    /// [`id`](Self::id), or `nil`.
    pub fn optional_id(value: Option<impl Display>) -> Self {
        value.map_or(Self(Cow::Borrowed("nil")), Self::id)
    }

    /// A version or build number read from the system or a toolchain (`27.2`, `26B118`): written
    /// only when it starts with a digit and holds nothing but digits, letters and dots, at most 24
    /// characters. Anything else is `<not-a-version>`.
    pub fn version(value: &str) -> Self {
        let is_version = (1..=24).contains(&value.len())
            && value.as_bytes()[0].is_ascii_digit()
            && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'.');
        Self(if is_version || reveals_private_values() {
            Cow::Owned(value.to_owned())
        } else {
            Cow::Borrowed("<not-a-version>")
        })
    }

    /// An error: its type, its case and its code in a release build; all of it in a development
    /// build.
    pub fn error<E: Error + 'static>(error: &E) -> Self {
        Self(Cow::Owned(if reveals_private_values() { format!("{error:?}") } else { error_summary(error) }))
    }

    /// The type of an error, which is always safe to write and usually enough to tell what failed.
    pub fn error_type<E: ?Sized>(_: &E) -> Self {
        Self(Cow::Borrowed(std::any::type_name::<E>()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl Display for LogValue {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// What an error says without its words: its type, the case of an enum of Trail's, its Trail code
/// or the system's error number.
fn error_summary<E: Error + 'static>(error: &E) -> String {
    let type_name = std::any::type_name::<E>();
    let mut text = type_name.to_owned();
    let error: &(dyn Error + 'static) = error;
    if let Some(trail) = error.downcast_ref::<TrailError>() {
        text.push_str(&format!("[{}]", trail.code));
    } else if let Some(io) = error.downcast_ref::<std::io::Error>() {
        text.push_str(&format!("[{:?}", io.kind()));
        if let Some(code) = io.raw_os_error() {
            text.push_str(&format!(" {code}"));
        }
        text.push(']');
    } else if type_name.starts_with("trail_") {
        // Trail's error types derive `Debug`, so its first word is the case's name, written by the
        // compiler. Another crate's `Debug` can start with anything.
        let debug = format!("{error:?}");
        let case = &debug[..debug.find(|c: char| !c.is_ascii_alphanumeric()).unwrap_or(debug.len())];
        if !case.is_empty() && !type_name.ends_with(&format!("::{case}")) {
            text.push_str(&format!(".{case}"));
        }
    }
    text
}

fn hashed(text: &str) -> String {
    format!("<hash:{}>", hash::digest(text))
}

const ID_PREFIXES: [&str; 5] = ["ios-simulator:", "android-emulator:", "emulator-", "corr-", "uuid:"];

/// An id as a release log writes it. The check is a closed grammar, not a guess: an optional prefix
/// from a fixed list, then a UUID, a ULID, a long hexadecimal number or a decimal number. Nothing a
/// user names can have that shape and say something. Anything else is hashed, keeping a known prefix.
fn render_id(text: &str) -> String {
    let prefix = ID_PREFIXES.into_iter().find(|prefix| text.starts_with(prefix)).unwrap_or("");
    let body = &text[prefix.len()..];
    if is_generated(body) { text.to_owned() } else { format!("{prefix}{}", hashed(body)) }
}

fn is_generated(body: &str) -> bool {
    let bytes = body.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    if bytes.iter().all(u8::is_ascii_digit) {
        return true;
    }
    if bytes.len() == 36 {
        return bytes.iter().enumerate().all(|(index, byte)| {
            if [8, 13, 18, 23].contains(&index) { *byte == b'-' } else { byte.is_ascii_hexdigit() }
        });
    }
    if bytes.len() >= 16 && bytes.iter().all(u8::is_ascii_hexdigit) {
        return true;
    }
    // A ULID: 26 characters of Crockford base 32, with at least one digit.
    bytes.len() == 26
        && bytes.iter().any(u8::is_ascii_digit)
        && bytes.iter().all(|byte| byte.is_ascii_digit() || byte.is_ascii_uppercase())
}
