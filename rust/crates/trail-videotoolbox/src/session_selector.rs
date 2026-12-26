//! Which rate control a session is set up with, and the fallback between them.

use trail_base::{TrailError, TrailResult};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum H264RateControlMode {
    /// Low-latency rate control, High profile.
    LowLatency,
    /// Plain hardware encoding, Main profile.
    Compatible,
}

pub struct H264SessionSelector;

impl H264SessionSelector {
    /// Tries low latency first; the compatible mode's failure is the one reported.
    pub fn make<Session>(
        mut attempt: impl FnMut(H264RateControlMode) -> TrailResult<Session>,
        on_fallback: impl FnOnce(&TrailError),
    ) -> TrailResult<Session> {
        attempt(H264RateControlMode::LowLatency).or_else(|error| {
            on_fallback(&error);
            attempt(H264RateControlMode::Compatible)
        })
    }
}

#[cfg(test)]
mod tests {
    use trail_base::TrailErrorCode;

    use super::*;

    #[test]
    fn falls_back_to_compatible_h264_once() {
        let mut attempts = Vec::new();
        let mut fallbacks = 0;

        let selected = H264SessionSelector::make(
            |mode| {
                attempts.push(mode);
                match mode {
                    H264RateControlMode::LowLatency => {
                        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Rejected."))
                    }
                    H264RateControlMode::Compatible => Ok(mode),
                }
            },
            |_| fallbacks += 1,
        );

        assert_eq!(selected, Ok(H264RateControlMode::Compatible));
        assert_eq!(attempts, [H264RateControlMode::LowLatency, H264RateControlMode::Compatible]);
        assert_eq!(fallbacks, 1);
    }
}
