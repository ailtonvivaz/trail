//! Readers of the text Android writes about a crash, shared by the log stream and dropbox. Each
//! reads one documented line shape and copies what it says; nothing is reworded.

use trail_diagnostics::CrashFrame;

use crate::text::{split_runs, trim_blanks};

pub struct AndroidCrashText;

impl AndroidCrashText {
    /// The package a process belongs to: `com.x:remote` and `com.x:sandboxed_process0:…` are
    /// processes of `com.x`; native processes (`/system/bin/x`) have no package.
    pub fn package(of_process: Option<&str>) -> Option<String> {
        let name = of_process.filter(|name| !name.is_empty() && !name.starts_with('/'))?;
        name.split(':').next().map(str::to_owned)
    }

    /// `at com.x.Y.fire(CrashScreen.kt:50)`, `at java.lang.reflect.Method.invoke(Native Method)`.
    pub fn java_frame(line: &str, index: i64) -> Option<CrashFrame> {
        let body = trim_blanks(line).strip_prefix("at ")?;
        let frame = |symbol: &str, file: Option<String>, number: Option<i64>| CrashFrame {
            index,
            symbol: Some(symbol.to_owned()),
            file,
            line: number,
            raw: Some(line.to_owned()),
            ..CrashFrame::default()
        };
        let parts = body.strip_suffix(')').and_then(|inner| inner.rsplit_once('('));
        let Some((symbol, location)) = parts else {
            return Self::is_java_symbol(body).then(|| frame(body, None, None));
        };
        // React's component stack (`at RenderBomb (address at index.android.bundle:1:1375865)`,
        // `at RCTView (<anonymous>)`) rides in a JS fatal's message: a component, not a Java frame.
        if !Self::is_java_symbol(symbol) {
            return None;
        }
        let numbered = location.rsplit_once(':').and_then(|(file, number)| Some((file, number.parse().ok()?)));
        let (file, number) = match numbered {
            Some((file, number)) => (Some(file.to_owned()), Some(number)),
            None => (location.contains('.').then(|| location.to_owned()), None),
        };
        Some(frame(symbol, file, number))
    }

    /// A Java frame names a qualified method (`pkg.Class.method`): a dot, no space.
    fn is_java_symbol(symbol: &str) -> bool {
        symbol.contains('.') && !symbol.contains(char::is_whitespace)
    }

    /// `#00 pc 00000000000a1b2c  /apex/…/libc.so (kill+12) (BuildId: …)`.
    pub fn native_frame(line: &str) -> Option<CrashFrame> {
        let trimmed = trim_blanks(line);
        if !trimmed.starts_with('#') {
            return None;
        }
        let tokens = split_runs(trimmed, ' ', usize::MAX);
        if tokens.len() < 4 || tokens[1] != "pc" {
            return None;
        }
        let index = tokens[0][1..].parse().ok()?;
        let image_offset = u64::from_str_radix(tokens[2], 16).ok()?;
        let path = tokens[3];
        let after_path = &trimmed[trimmed.find(path)? + path.len()..];
        let inside = after_path
            .split_once(" (")
            .and_then(|(_, rest)| rest.split_once(')'))
            .map(|(inside, _)| inside)
            .filter(|inside| !inside.starts_with("BuildId:"));
        let with_offset = |inside: &str| {
            let (symbol, offset) = inside.rsplit_once('+')?;
            Some((symbol.to_owned(), offset.parse().ok()?))
        };
        let (symbol, symbol_offset) = match inside {
            Some(inside) => match with_offset(inside) {
                Some((symbol, offset)) => (Some(symbol), Some(offset)),
                None => (Some(inside.to_owned()), None),
            },
            None => (None, None),
        };
        Some(CrashFrame {
            index,
            image: path.split('/').rfind(|part| !part.is_empty()).map(str::to_owned),
            symbol,
            symbol_offset,
            image_offset: Some(image_offset),
            raw: Some(line.to_owned()),
            ..CrashFrame::default()
        })
    }

    /// `signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0` (debuggerd) and
    /// `Fatal signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), …` (libc): the signal name and the code's.
    pub fn signal(line: &str) -> Option<(String, Option<String>)> {
        let (_, rest) = line.split_once("signal ")?;
        let rest = &rest[rest.find('(')?..];
        let close = rest.find(')')?;
        let name = &rest[1..close];
        if !name.starts_with("SIG") {
            return None;
        }
        let code = rest[close..]
            .split_once("code ")
            .and_then(|(_, after)| after[after.find('(')?..][1..].split_once(')'))
            .map(|(code, _)| code.to_owned());
        Some((name.to_owned(), code))
    }

    /// `pid: 4890, tid: 4890, name: e.nativeandroid  >>> com.trail.sample.nativeandroid <<<`.
    pub fn debuggerd_process(line: &str) -> Option<(i32, Option<String>)> {
        let trimmed = trim_blanks(line);
        let rest = trimmed.strip_prefix("pid: ")?;
        let pid = leading_number(rest).parse().ok()?;
        let process =
            trimmed.split_once(">>> ").and_then(|(_, rest)| rest.split_once(" <<<")).map(|(name, _)| name.to_owned());
        Some((pid, process))
    }

    /// The value of `Key: value` when `line` is that key.
    pub fn value<'a>(of_key: &str, line: &'a str) -> Option<&'a str> {
        line.strip_prefix(of_key)?.strip_prefix(": ")
    }

    /// `Abort message: 'TRAIL-CRASH-V1:abort'` → the text between the quotes.
    pub fn abort_message(line: &str) -> Option<String> {
        let quoted = Self::value("Abort message", trim_blanks(line))?;
        let inner = quoted.strip_prefix('\'').and_then(|rest| rest.strip_suffix('\''));
        Some(inner.unwrap_or(quoted).to_owned())
    }

    /// The exception type of a Java exception line (`com.x.Boom: message` → `com.x.Boom`).
    pub fn exception_type(line: &str) -> Option<String> {
        let head = split_runs(line, ':', 1).first().copied().unwrap_or(line);
        let candidate = trim_blanks(head);
        (!candidate.is_empty() && !candidate.contains(' ')).then(|| candidate.to_owned())
    }

    /// React Native's fatal on Android surfaces as this Java exception.
    pub fn is_javascript_fatal(exception_type: Option<&str>) -> bool {
        exception_type.is_some_and(|name| name.ends_with("JavascriptException"))
    }
}

/// The digits `text` starts with.
pub(crate) fn leading_number(text: &str) -> &str {
    &text[..text.find(|c: char| !c.is_numeric()).unwrap_or(text.len())]
}
