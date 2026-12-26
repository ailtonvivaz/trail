//! The road of a device's trip as the `locationTripPath` topic publishes it: once per trip, keyed
//! by `path_revision`, which the `locationTrip` status repeats while the trip plays.

use trail_location::{LocationCoordinates, LocationPlace};

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonLocationTripPathState {
    pub path_revision: u64,
    pub points: Vec<LocationCoordinates>,
    pub destination: Option<LocationPlace>,
}

impl DaemonLocationTripPathState {
    /// Revision 0 and no points: before the device's first trip, and after a teleport or clear.
    pub const EMPTY: Self = Self { path_revision: 0, points: Vec::new(), destination: None };
}
