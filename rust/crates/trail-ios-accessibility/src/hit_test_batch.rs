//! Several hit-tests over one prepared reader.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

pub(crate) const MAXIMUM_POINT_COUNT: usize = 64;

/// Prepares once, makes every hit-test in order and cleans up however it ends. A `Point` is a
/// screen point, or one with how to ask for it.
pub(crate) fn perform<Point: Copy, Context, Output>(
    points: &[Point],
    check_cancelled: impl Fn() -> TrailResult<()>,
    prepare: impl FnOnce() -> TrailResult<Context>,
    cleanup: impl FnOnce(&Context),
    mut hit_test: impl FnMut(&Context, Point) -> TrailResult<Option<Output>>,
) -> TrailResult<Vec<Option<Output>>> {
    if points.is_empty() {
        return Ok(Vec::new());
    }
    if points.len() > MAXIMUM_POINT_COUNT {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "An iOS Simulator accessibility hit-test batch is too large.",
        )
        .detail("actualPointCount", points.len().to_string())
        .detail("maximumPointCount", MAXIMUM_POINT_COUNT.to_string()));
    }

    check_cancelled()?;
    let context = prepare()?;
    let results = points
        .iter()
        .map(|&point| {
            check_cancelled()?;
            hit_test(&context, point)
        })
        .collect();
    cleanup(&context);
    results
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use trail_runtime::ScreenPoint;

    use super::*;

    fn point(x: f64, y: f64) -> ScreenPoint {
        ScreenPoint::new(x, y).expect("a finite point")
    }

    #[test]
    fn an_empty_batch_returns_without_preparing_native_state() {
        let (prepared, cleaned) = (Cell::new(0), Cell::new(0));
        let results: Vec<Option<i32>> = perform(
            &[],
            || Ok(()),
            || {
                prepared.set(prepared.get() + 1);
                Ok(1)
            },
            |_| cleaned.set(cleaned.get() + 1),
            |_, _: ScreenPoint| Ok(Some(1)),
        )
        .expect("an empty batch");
        assert!(results.is_empty());
        assert_eq!((prepared.get(), cleaned.get()), (0, 0));
    }

    #[test]
    fn a_batch_prepares_once_and_keeps_point_order_nils_and_cardinality() {
        let points = [point(3.0, 30.0), point(1.0, 10.0), point(2.0, 20.0)];
        let (prepared, cleaned) = (Cell::new(0), Cell::new(0));
        let mut observed = Vec::new();
        let results = perform(
            &points,
            || Ok(()),
            || {
                prepared.set(prepared.get() + 1);
                Ok("shared-native-context")
            },
            |context| {
                assert_eq!(*context, "shared-native-context");
                cleaned.set(cleaned.get() + 1);
            },
            |context, point| {
                assert_eq!(*context, "shared-native-context");
                observed.push(point);
                Ok((point.x != 1.0).then_some(point.x as i32))
            },
        )
        .expect("a batch");
        assert_eq!((prepared.get(), cleaned.get()), (1, 1));
        assert_eq!(observed, points);
        assert_eq!(results, [Some(3), None, Some(2)]);
    }

    #[test]
    fn an_oversized_batch_fails_before_preparing_native_state() {
        let prepared = Cell::new(0);
        let points = vec![point(0.0, 0.0); MAXIMUM_POINT_COUNT + 1];
        let outcome: TrailResult<Vec<Option<i32>>> = perform(
            &points,
            || Ok(()),
            || {
                prepared.set(prepared.get() + 1);
                Ok(1)
            },
            |_| {},
            |_, _| Ok(Some(1)),
        );
        assert_eq!(outcome.map_err(|error| error.code), Err(TrailErrorCode::InvalidArgument));
        assert_eq!(prepared.get(), 0);
    }
}
