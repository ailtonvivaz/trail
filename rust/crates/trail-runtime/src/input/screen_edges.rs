//! Screen edges a contact begins on. SpringBoard takes the system edge gestures (Home, App
//! Switcher, Control Center, Notification Center) only from a contact marked with its edge: an
//! unmarked touch at the bottom edge reaches the app instead. One rule for every iOS target
//! (Simulator and physical iPhone), so a drag that starts at the edge behaves the same on both.

use super::NormalizedPoint;

/// A set of edges, as bits: bottom 1, left 2, right 4, top 8.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub struct ScreenEdges(pub u8);

impl ScreenEdges {
    pub const BOTTOM: Self = Self(1 << 0);
    pub const LEFT: Self = Self(1 << 1);
    pub const RIGHT: Self = Self(1 << 2);
    pub const TOP: Self = Self(1 << 3);

    /// How close to an edge, in normalized screen units of the panel's native (portrait) space, a
    /// contact counts as starting on it.
    pub const MARGIN: f64 = 0.02;

    /// The edges of a contact beginning at (`x`, `y`), normalized in the panel's native space.
    pub fn starting_at_xy(x: f64, y: f64) -> Self {
        let mut edges = 0;
        if y >= 1.0 - Self::MARGIN {
            edges |= Self::BOTTOM.0;
        }
        if y <= Self::MARGIN {
            edges |= Self::TOP.0;
        }
        if x <= Self::MARGIN {
            edges |= Self::LEFT.0;
        }
        if x >= 1.0 - Self::MARGIN {
            edges |= Self::RIGHT.0;
        }
        Self(edges)
    }

    pub fn starting_at(point: NormalizedPoint) -> Self {
        Self::starting_at_xy(point.x, point.y)
    }

    pub fn contains(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }

    pub fn is_empty(self) -> bool {
        self.0 == 0
    }
}
