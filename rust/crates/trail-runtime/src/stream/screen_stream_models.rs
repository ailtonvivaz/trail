//! The generation of a screen stream.

use trail_base::{TrailError, TrailErrorCode};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ScreenStreamEpoch(u64);

impl ScreenStreamEpoch {
    pub fn new(raw_value: u64) -> Result<Self, TrailError> {
        if raw_value == 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A screen stream epoch must be positive.",
            ));
        }
        Ok(Self(raw_value))
    }

    pub fn raw_value(self) -> u64 {
        self.0
    }
}
