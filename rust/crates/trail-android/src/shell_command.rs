//! The one POSIX quoting for text that reaches the device shell. `adb shell <args>` joins its
//! arguments with spaces and hands the result to the device's `sh`, which parses it again: any
//! `&`, `;`, `$(...)`, quote or space inside an argument is shell syntax unless it is quoted here
//! first.

/// Quoting of one word for the device shell.
pub struct AndroidShell;

impl AndroidShell {
    /// `value` as exactly one shell word: single quotes around it, each inner `'` written as
    /// `'\''` (close, escaped quote, reopen). The empty string is `''`.
    pub fn quote(value: &str) -> String {
        format!("'{}'", value.replace('\'', "'\\''"))
    }

    /// Like [`quote`](Self::quote), but a value made only of characters no shell reads (ASCII
    /// letters, digits and `_ . / : @ % + , - =`: a package name, a PIN, a path, base64; a word
    /// here is never the first of a command, so `=` cannot start an assignment) stays as it is, so
    /// ordinary commands read the same on the wire. Still exactly one shell word.
    pub fn quote_unless_plain(value: &str) -> String {
        if Self::is_plain(value) { value.to_owned() } else { Self::quote(value) }
    }

    pub fn is_plain(value: &str) -> bool {
        !value.is_empty() && value.chars().all(|c| c.is_ascii_alphanumeric() || "_./:@%+,-=".contains(c))
    }
}

/// One word of a command for the device shell.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AndroidShellWord {
    /// Trusted text written in Trail's source, emitted unquoted.
    Literal(String),
    /// Data from outside Trail, emitted as exactly one shell word.
    Value(String),
}

impl AndroidShellWord {
    pub fn value(value: impl Into<String>) -> Self {
        Self::Value(value.into())
    }

    pub fn rendered(&self) -> String {
        match self {
            Self::Literal(text) => text.clone(),
            Self::Value(text) => AndroidShell::quote_unless_plain(text),
        }
    }
}

/// Only text written in the source becomes a literal by conversion: a `String` built at run time
/// has to say [`AndroidShellWord::value`].
impl From<&'static str> for AndroidShellWord {
    fn from(literal: &'static str) -> Self {
        Self::Literal(literal.to_owned())
    }
}

/// A command for the device shell, built word by word. A word is either a literal the Trail source
/// wrote (a command name, a flag, an Android constant: emitted as is) or a value that came from
/// outside (a URL, text, a bundle id, a path, a locale: quoted unless it holds only characters no
/// shell reads).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidShellCommand {
    pub words: Vec<AndroidShellWord>,
}

impl AndroidShellCommand {
    pub fn new<W: Into<AndroidShellWord>>(words: impl IntoIterator<Item = W>) -> Self {
        Self { words: words.into_iter().map(Into::into).collect() }
    }

    /// The command line the device shell parses.
    pub fn script(&self) -> String {
        self.words.iter().map(AndroidShellWord::rendered).collect::<Vec<_>>().join(" ")
    }

    /// Arguments for `adb [-s serial]`: `shell` and one argument per word. adb joins them with
    /// spaces for the device shell, which is why every external word is already quoted here.
    pub fn adb_arguments(&self) -> Vec<String> {
        std::iter::once("shell".to_owned()).chain(self.words.iter().map(AndroidShellWord::rendered)).collect()
    }
}
