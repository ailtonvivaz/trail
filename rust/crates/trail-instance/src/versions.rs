//! Which versions of an app instance engine Trail drives, from the one it was tested with.
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::invalid_reply;

/// Accepts `found` for an engine Trail was tested with at `tested`: that version or a later one of
/// the same minor while the engine is at version 0, where a minor release may break anything, and
/// of the same major from 1.0 on. The refusal names both versions, under `reason`.
pub fn require_version(engine: &str, reason: &str, tested: &str, found: &str) -> TrailResult<()> {
    let Some((minimum, version)) = numbers(tested).zip(numbers(found)) else {
        return Err(invalid_reply(reason));
    };
    let [major, minor, _] = minimum;
    let limit = if major == 0 { [0, minor + 1, 0] } else { [major + 1, 0, 0] };
    if version >= minimum && version < limit {
        return Ok(());
    }
    let before = limit.map(|number| number.to_string()).join(".");
    Err(TrailError::new(
        TrailErrorCode::RunnerIncompatible,
        format!("{engine} {found} is not supported. Use version {tested} or later, earlier than {before}."),
    )
    .detail("reason", reason)
    .detail("found", found)
    .detail("minimum", tested)
    .detail("before", before))
}

/// `major.minor.patch`, in digits only.
fn numbers(version: &str) -> Option<[u64; 3]> {
    let mut parts = version.split('.').map(|part| {
        let digits = part.bytes().all(|byte| byte.is_ascii_digit());
        digits.then(|| part.parse().ok()).flatten()
    });
    let numbers = [parts.next()??, parts.next()??, parts.next()??];
    parts.next().is_none().then_some(numbers)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn accepted(tested: &str, found: &str) -> bool {
        require_version("engine", "version", tested, found).is_ok()
    }

    #[test]
    fn version_zero_accepts_only_the_tested_minor() {
        for found in ["0.112.0", "0.112.9", "0.112.10"] {
            assert!(accepted("0.112.0", found), "{found}");
        }
        for found in ["0.111.0", "0.111.9", "0.113.0", "0.1120.0", "1.0.0", "1.4.2", "1.112.0", "2.0.0"] {
            assert!(!accepted("0.112.0", found), "{found}");
        }
    }

    #[test]
    fn from_1_0_the_tested_major_is_accepted() {
        for found in ["1.0.0", "1.0.9", "1.4.2", "1.40.0"] {
            assert!(accepted("1.0.0", found), "{found}");
        }
        for found in ["0.112.0", "0.112.9", "0.113.0", "2.0.0"] {
            assert!(!accepted("1.0.0", found), "{found}");
        }
    }

    #[test]
    fn nothing_before_the_tested_version_is_accepted() {
        for (tested, found) in [("0.112.1", "0.112.0"), ("1.4.2", "1.4.1"), ("1.4.2", "1.3.9")] {
            assert!(!accepted(tested, found), "{found} before {tested}");
        }
    }

    #[test]
    fn a_refusal_names_the_version_found_and_the_ones_accepted() {
        let error = require_version("apksim", "android_engine_version", "0.112.0", "0.113.0").unwrap_err();
        assert_eq!(
            error.message,
            "apksim 0.113.0 is not supported. Use version 0.112.0 or later, earlier than 0.113.0."
        );
        for (key, value) in
            [("reason", "android_engine_version"), ("found", "0.113.0"), ("minimum", "0.112.0"), ("before", "0.113.0")]
        {
            assert_eq!(error.detail_value(key), Some(value));
        }
    }

    #[test]
    fn what_is_not_a_version_is_refused_without_being_repeated() {
        for found in [
            "",
            "latest",
            "0.112",
            "0.112.x",
            "0.112.0.1",
            "0.112.+1",
            "0.112.-1",
            " 0.112.0",
            "0.112.0 ",
            "v0.112.0",
            "0.112.0+build",
            "0.112.0-rc1",
            "1.0.0-beta.1",
            "99999999999999999999.0.0",
        ] {
            let error = require_version("engine", "version", "0.112.0", found).unwrap_err();
            assert_eq!(error.detail_value("found"), None, "{found}");
            assert_eq!(error.detail_value("reason"), Some("version"));
        }
    }
}
