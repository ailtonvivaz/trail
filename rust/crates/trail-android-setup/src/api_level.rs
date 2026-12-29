//! Android API levels and their spelling in the SDK.

/// Both `android-37` and `android-37.0` name API 37. Keep the spelling for package
/// lookup and AVD files. A nonzero minor or a preview is a different image.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ImageVersion {
    pub level: u32,
    dotted: bool,
}

impl ImageVersion {
    pub fn base(level: u32) -> Self {
        Self { level, dotted: false }
    }

    pub(crate) fn candidates(level: u32) -> [Self; 2] {
        [Self::base(level), Self { level, dotted: true }]
    }

    pub fn parse(value: &str) -> Option<Self> {
        let major = value.strip_suffix(".0").unwrap_or(value);
        let level = major.parse::<u32>().ok()?;
        if level.to_string() != major {
            return None;
        }
        Some(Self { level, dotted: major != value })
    }

    pub(crate) fn from_segment(segment: &str) -> Option<Self> {
        Self::parse(segment.strip_prefix("android-")?)
    }
}

impl std::fmt::Display for ImageVersion {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}{}", self.level, if self.dotted { ".0" } else { "" })
    }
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
    fn base_images_accept_an_optional_zero_minor_and_preserve_the_package_name() {
        for (version, level) in [("36", 36), ("37", 37), ("37.0", 37)] {
            let image = super::ImageVersion::from_segment(&format!("android-{version}")).unwrap();
            assert_eq!(image.level, level);
            assert_eq!(image.to_string(), version);
        }
        for segment in ["android-37.1", "android-37.0-beta", "android-37.", "android-Baklava"] {
            assert_eq!(super::ImageVersion::from_segment(segment), None);
        }
        assert_eq!(super::leading("android-37.0"), Some(37));
        assert_eq!(super::leading("android-Baklava"), None);
    }
}
