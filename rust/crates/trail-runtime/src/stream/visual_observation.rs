//! The visual signal of a wait: a small luma sample of the screen and how much it differs.

use std::fmt::Write as _;

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use trail_base::{TrailError, TrailErrorCode};

use super::ScreenStreamEpoch;
use crate::DeviceId;
use crate::screen::ScreenGeometry;
use crate::session::DeviceSessionConnection;

pub mod visual_observation_limits {
    pub const SAMPLE_WIDTH: usize = 32;
    pub const SAMPLE_HEIGHT: usize = 32;
    pub const SAMPLE_BYTE_COUNT: usize = SAMPLE_WIDTH * SAMPLE_HEIGHT;
    pub const MAXIMUM_DIFFERENCE_PERMILLE: u16 = 1_000;
}

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct PlatformVisualSample {
    pub epoch: ScreenStreamEpoch,
    pub sequence: u64,
    pub captured_at_monotonic_nanoseconds: u64,
    pub geometry: ScreenGeometry,
    pub luma: Vec<u8>,
}

impl PlatformVisualSample {
    pub fn new(
        epoch: ScreenStreamEpoch,
        sequence: u64,
        captured_at_monotonic_nanoseconds: u64,
        geometry: ScreenGeometry,
        luma: Vec<u8>,
    ) -> Result<Self, TrailError> {
        let invalid =
            |message: &str| Err(TrailError::new(TrailErrorCode::InvalidArgument, message));
        if sequence == 0 {
            return invalid("A visual observation sequence must be positive.");
        }
        if luma.len() != visual_observation_limits::SAMPLE_BYTE_COUNT {
            return invalid("A visual observation must contain exactly 1024 luma bytes.");
        }
        Ok(Self {
            epoch,
            sequence,
            captured_at_monotonic_nanoseconds,
            geometry,
            luma,
        })
    }

    pub fn difference_permille(&self, other: &Self) -> u16 {
        if self.geometry != other.geometry {
            return visual_observation_limits::MAXIMUM_DIFFERENCE_PERMILLE;
        }
        let total: u64 = self
            .luma
            .iter()
            .zip(&other.luma)
            .map(|(&a, &b)| u64::from(a.abs_diff(b)))
            .sum();
        let maximum = 255 * visual_observation_limits::SAMPLE_BYTE_COUNT as u64;
        ((total * 1_000 + maximum / 2) / maximum).min(1_000) as u16
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct VisualObservationReference {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub mutation_sequence: u64,
    pub epoch: ScreenStreamEpoch,
    pub sequence: u64,
    pub fingerprint: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct VisualObservation {
    pub reference: VisualObservationReference,
    pub captured_at_monotonic_nanoseconds: u64,
    pub geometry: ScreenGeometry,
    pub(crate) sample: PlatformVisualSample,
}

impl VisualObservation {
    pub fn new(
        sample: PlatformVisualSample,
        device_id: DeviceId,
        session_id: impl Into<String>,
        generation: u64,
        mutation_sequence: u64,
    ) -> Self {
        let mut fingerprint = String::with_capacity(64);
        for byte in Sha256::digest(&sample.luma) {
            // Writing to a `String` cannot fail.
            let _ = write!(fingerprint, "{byte:02x}");
        }
        Self {
            reference: VisualObservationReference {
                device_id,
                session_id: session_id.into(),
                generation,
                mutation_sequence,
                epoch: sample.epoch,
                sequence: sample.sequence,
                fingerprint,
            },
            captured_at_monotonic_nanoseconds: sample.captured_at_monotonic_nanoseconds,
            geometry: sample.geometry,
            sample,
        }
    }

    pub fn epoch(&self) -> ScreenStreamEpoch {
        self.reference.epoch
    }

    pub fn sequence(&self) -> u64 {
        self.reference.sequence
    }

    pub fn fingerprint(&self) -> &str {
        &self.reference.fingerprint
    }

    pub fn difference_permille(&self, other: &Self) -> u16 {
        self.sample.difference_permille(&other.sample)
    }
}

#[async_trait]
pub trait PlatformVisualObservationSubscription: Send + Sync {
    /// Returns the newest bounded sample. It does not dequeue every framebuffer callback.
    ///
    /// Its future is dropped when the synchronization deadline passes, so a sample that takes
    /// seconds (a screenshot over USB) must not hold anything a dropped caller cannot release.
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError>;

    /// Synchronously releases the source observation owner. Repeated calls are idempotent.
    fn cancel(&self);
}

#[async_trait]
pub trait VisualOutputConnection: DeviceSessionConnection {
    async fn open_visual_observation(
        &self,
    ) -> Result<Box<dyn PlatformVisualObservationSubscription>, TrailError>;
}
