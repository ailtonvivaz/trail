mod dtuhid;
mod focus;
mod input;
mod perception;
mod targeting;
mod touch;
mod typing;

use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenRect};

fn geometry(width: f64, height: f64) -> ScreenGeometry {
    let viewport = ScreenRect::new(0.0, 0.0, width, height).unwrap();
    ScreenGeometry::new(viewport, None, 3.0, None, None, None).unwrap()
}

fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).unwrap()
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
    ScreenRect::new(x, y, width, height).unwrap()
}
