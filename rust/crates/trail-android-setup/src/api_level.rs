//! How Android API levels are read from package paths and SDK folder names.
//!
//! Levels are whole numbers (`android-36`). Newer packages also carry a minor version
//! (`android-37.0`): the two readings below decide what happens to it, so it changes here.

/// The level of a package path or SDK folder segment that is exactly `android-<level>`. A segment
/// with a minor version (`android-37.0`) or a preview name has none.
pub(crate) fn exact(segment: &str) -> Option<u32> {
    segment.strip_prefix("android-")?.parse().ok()
}

/// The level a path component of an AVD's image folder starts with: `android-37.0` is 37.
pub(crate) fn leading(component: &str) -> Option<u32> {
    let rest = component.strip_prefix("android-")?;
    rest[..rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(rest.len())].parse().ok()
}

/// `16` for API 36; `None` for an API this table does not know.
pub(crate) fn marketing_version(api_level: u32) -> Option<&'static str> {
    Some(match api_level {
        36 => "16",
        35 => "15",
        34 => "14",
        33 => "13",
        32 => "12L",
        31 => "12",
        30 => "11",
        29 => "10",
        28 => "9",
        27 => "8.1",
        26 => "8.0",
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_minor_version_counts_only_in_an_image_folder() {
        assert_eq!(super::exact("android-36"), Some(36));
        assert_eq!(super::exact("android-37.0"), None);
        assert_eq!(super::leading("android-37.0"), Some(37));
        assert_eq!(super::leading("android-Baklava"), None);
    }
}
