use crate::location_models::LocationCoordinates;
use crate::location_places_models::{LOG, LocationPlacesLimits};
use trail_logging::LogValue;

const METERS_PER_DEGREE: f64 = 6_371_008.8 * std::f64::consts::PI / 180.0;
const MAXIMUM_DOUBLINGS: usize = 40;

/// Douglas-Peucker on local metres: keeps the shape of a road (what the map draws and the device
/// follows) with far fewer points than a resolver packs into its bends.
pub struct LocationPathSimplifier;

impl LocationPathSimplifier {
    pub const DEFAULT_TOLERANCE_METERS: f64 = 2.0;

    /// [`Self::simplified_with`] at the defaults: 2 m and the most points a trip path holds.
    pub fn simplified(points: &[LocationCoordinates]) -> Vec<LocationCoordinates> {
        Self::simplified_with(
            points,
            Self::DEFAULT_TOLERANCE_METERS,
            LocationPlacesLimits::MAXIMUM_POINTS_PER_TRIP_PATH,
        )
    }

    /// Endpoints are always kept. Starts at `tolerance_meters` and doubles it until the result has
    /// at most `maximum_points` points. Fewer than three points come back unchanged.
    pub fn simplified_with(
        points: &[LocationCoordinates],
        tolerance_meters: f64,
        maximum_points: usize,
    ) -> Vec<LocationCoordinates> {
        if points.len() <= 2 {
            return points.to_vec();
        }
        let limit = maximum_points.max(2);
        let local = project(points);
        let mut tolerance = tolerance_meters.max(0.001);
        for _ in 0..=MAXIMUM_DOUBLINGS {
            let kept = kept_indices(&local, tolerance);
            if kept.len() <= limit {
                return kept.into_iter().map(|index| points[index]).collect();
            }
            tolerance *= 2.0;
        }
        // Unreachable in practice (the tolerance outgrows the planet); never exceed the cap anyway.
        LOG.debug(
            "Simplifier fell back to uniform decimation",
            &[("points", LogValue::public(points.len())), ("limit", LogValue::public(limit))],
        );
        let step = (points.len() - 1) as f64 / (limit - 1) as f64;
        (0..limit).map(|index| points[(points.len() - 1).min((index as f64 * step).round() as usize)]).collect()
    }
}

/// Equirectangular projection around the first point.
fn project(points: &[LocationCoordinates]) -> Vec<(f64, f64)> {
    let origin = points[0];
    let scale = (origin.latitude * std::f64::consts::PI / 180.0).cos();
    points
        .iter()
        .map(|point| {
            (
                (point.longitude - origin.longitude) * scale * METERS_PER_DEGREE,
                (point.latitude - origin.latitude) * METERS_PER_DEGREE,
            )
        })
        .collect()
}

/// Iterative (a long road must not recurse thousands of frames deep).
fn kept_indices(points: &[(f64, f64)], tolerance: f64) -> Vec<usize> {
    let mut keep = vec![false; points.len()];
    keep[0] = true;
    keep[points.len() - 1] = true;
    let mut stack = vec![(0, points.len() - 1)];
    while let Some((first, last)) = stack.pop() {
        if last - first <= 1 {
            continue;
        }
        let mut farthest = 0.0;
        let mut farthest_index = None;
        for index in (first + 1)..last {
            let offset = distance_to_segment(points[index], points[first], points[last]);
            if offset > farthest {
                farthest = offset;
                farthest_index = Some(index);
            }
        }
        if let Some(index) = farthest_index
            && farthest > tolerance
        {
            keep[index] = true;
            stack.push((first, index));
            stack.push((index, last));
        }
    }
    (0..points.len()).filter(|index| keep[*index]).collect()
}

fn distance_to_segment(point: (f64, f64), a: (f64, f64), b: (f64, f64)) -> f64 {
    let dx = b.0 - a.0;
    let dy = b.1 - a.1;
    let length_squared = dx * dx + dy * dy;
    if length_squared <= 0.0 {
        return (point.0 - a.0).hypot(point.1 - a.1);
    }
    let t = (((point.0 - a.0) * dx + (point.1 - a.1) * dy) / length_squared).clamp(0.0, 1.0);
    (point.0 - (a.0 + t * dx)).hypot(point.1 - (a.1 + t * dy))
}
