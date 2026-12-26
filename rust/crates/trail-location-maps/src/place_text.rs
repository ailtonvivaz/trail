//! How both services write a place's name and address line.

use trail_location::LocationCoordinates;

const MAXIMUM_ADDRESS_CHARACTERS: usize = 80;

/// The name of a point no service named: its coordinates.
pub(crate) fn coordinate_name(value: LocationCoordinates) -> String {
    format!("{:.5}, {:.5}", value.latitude, value.longitude)
}

/// The address line cut to what a place shows, or nothing when it is empty.
pub(crate) fn address_line(parts: &[&str]) -> Option<String> {
    let line = parts.join(", ");
    (!line.is_empty()).then(|| line.chars().take(MAXIMUM_ADDRESS_CHARACTERS).collect())
}
