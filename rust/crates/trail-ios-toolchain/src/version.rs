use std::fmt;
use std::str::FromStr;

/// A dotted toolchain version, compared major first and then minor.
///
/// Trail's minimums are point releases (Xcode 26.2, macOS 26.3), so a major-only comparison is not
/// enough: 26.1 and 26.2 differ in what the simulator guest ships.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct IosSimulatorVersion {
    pub major: i64,
    pub minor: i64,
}

impl IosSimulatorVersion {
    pub const fn new(major: i64, minor: i64) -> Self {
        Self { major, minor }
    }

    /// Reads `26`, `26.2` or `26.4.1`; anything the first two fields cannot be read from is `None`.
    pub fn parse(text: &str) -> Option<Self> {
        let mut fields = text.split('.');
        let major = i64::from_str(fields.next()?).ok()?;
        let minor = match fields.next() {
            Some(field) => i64::from_str(field).ok()?,
            None => 0,
        };
        Some(Self { major, minor })
    }
}

impl fmt::Display for IosSimulatorVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}", self.major, self.minor)
    }
}

/// The macOS this process runs on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OperatingSystemVersion {
    pub major: i64,
    pub minor: i64,
    pub patch: i64,
}

impl OperatingSystemVersion {
    pub fn parse(text: &str) -> Option<Self> {
        let mut fields = text.trim().split('.').map(|field| i64::from_str(field).ok());
        let major = fields.next()??;
        Some(Self { major, minor: fields.next().flatten().unwrap_or(0), patch: fields.next().flatten().unwrap_or(0) })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn two_and_three_field_versions_read_anything_else_does_not() {
        assert_eq!(IosSimulatorVersion::parse("26"), Some(IosSimulatorVersion::new(26, 0)));
        assert_eq!(IosSimulatorVersion::parse("26.2"), Some(IosSimulatorVersion::new(26, 2)));
        assert_eq!(IosSimulatorVersion::parse("26.4.1"), Some(IosSimulatorVersion::new(26, 4)));
        assert_eq!(IosSimulatorVersion::parse("beta"), None);
        assert_eq!(IosSimulatorVersion::parse("26.x"), None);
    }

    #[test]
    fn minor_versions_order_as_numbers() {
        assert!(IosSimulatorVersion::new(26, 2) < IosSimulatorVersion::new(26, 10));
        assert!(IosSimulatorVersion::new(26, 10) < IosSimulatorVersion::new(27, 0));
    }
}
