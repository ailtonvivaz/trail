//! Points, sizes, rects and transforms: Core Graphics' own on the Mac, the same four shapes
//! elsewhere, so the drawing rules are written once.

#[cfg(target_os = "macos")]
pub use objc2_core_foundation::{CGAffineTransform, CGPoint, CGRect, CGSize};

#[cfg(not(target_os = "macos"))]
pub use shapes::{CGAffineTransform, CGPoint, CGRect, CGSize};

#[cfg(not(target_os = "macos"))]
mod shapes {
    #[derive(Debug, Clone, Copy, PartialEq, Default)]
    pub struct CGPoint {
        pub x: f64,
        pub y: f64,
    }

    #[derive(Debug, Clone, Copy, PartialEq, Default)]
    pub struct CGSize {
        pub width: f64,
        pub height: f64,
    }

    #[derive(Debug, Clone, Copy, PartialEq, Default)]
    pub struct CGRect {
        pub origin: CGPoint,
        pub size: CGSize,
    }

    /// `x' = a·x + c·y + tx`, `y' = b·x + d·y + ty`.
    #[derive(Debug, Clone, Copy, PartialEq)]
    pub struct CGAffineTransform {
        pub a: f64,
        pub b: f64,
        pub c: f64,
        pub d: f64,
        pub tx: f64,
        pub ty: f64,
    }

    impl CGAffineTransform {
        /// This transform, then `next`.
        pub(crate) fn then(self, next: Self) -> Self {
            Self {
                a: self.a * next.a + self.b * next.c,
                b: self.a * next.b + self.b * next.d,
                c: self.c * next.a + self.d * next.c,
                d: self.c * next.b + self.d * next.d,
                tx: self.tx * next.a + self.ty * next.c + next.tx,
                ty: self.tx * next.b + self.ty * next.d + next.ty,
            }
        }

        /// The point this transform takes `x`, `y` to.
        pub(crate) fn point(&self, x: f64, y: f64) -> CGPoint {
            CGPoint { x: self.a * x + self.c * y + self.tx, y: self.b * x + self.d * y + self.ty }
        }
    }
}
