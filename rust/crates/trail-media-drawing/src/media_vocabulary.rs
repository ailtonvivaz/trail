//! The words the pictures of a device are described with.

/// Clockwise quarter turns between a panel's native buffer and the picture as the interface draws it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ScreenContentRotation {
    None = 0,
    Clockwise90 = 1,
    Clockwise180 = 2,
    CounterClockwise90 = 3,
}

impl ScreenContentRotation {
    pub fn from_raw(raw: i64) -> Option<Self> {
        match raw {
            0 => Some(Self::None),
            1 => Some(Self::Clockwise90),
            2 => Some(Self::Clockwise180),
            3 => Some(Self::CounterClockwise90),
            _ => None,
        }
    }

    pub fn swaps_axes(self) -> bool {
        matches!(self, Self::Clockwise90 | Self::CounterClockwise90)
    }
}

/// The panel a foldable device lights: the cover while folded, the inner panel while unfolded.
pub use trail_daemon_services::CaptureFoldPanel as FoldPanel;

/// The foldable poses by name, in menu order: the shape of the fold, apart from how the device is
/// held.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FoldPoseName {
    Closed,
    Tent,
    Laptop,
    Book,
    Open,
}

impl FoldPoseName {
    pub const ALL: [Self; 5] = [Self::Closed, Self::Tent, Self::Laptop, Self::Book, Self::Open];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Closed => "closed",
            Self::Tent => "tent",
            Self::Laptop => "laptop",
            Self::Book => "book",
            Self::Open => "open",
        }
    }

    /// The orientation the daemon's preset turns the device to (`DevicePhysicalOrientation` raw
    /// value), so the 3D model can start toward a pose before the daemon reaches it; `None` for a
    /// pose that leaves the device held as it is.
    pub fn own_orientation(self) -> Option<&'static str> {
        match self {
            Self::Tent | Self::Laptop => Some("landscapeLeft"),
            Self::Closed | Self::Book | Self::Open => None,
        }
    }

    /// The orientation the pose is drawn in when nothing says how the device is held.
    pub fn preset_orientation(self) -> &'static str {
        self.own_orientation().unwrap_or("portrait")
    }

    pub fn preset_panel(self) -> FoldPanel {
        match self {
            Self::Closed | Self::Tent => FoldPanel::Cover,
            Self::Laptop | Self::Book | Self::Open => FoldPanel::Inner,
        }
    }
}

/// How the screen is shown to simulate a vision condition: a color matrix in linear light
/// (row-major 3x3) or a blur, in points.
#[derive(Debug, Clone, PartialEq)]
pub enum ScreenVisionEffect {
    None,
    ColorMatrix(Vec<f64>),
    GaussianBlur { standard_deviation: f64 },
}

impl ScreenVisionEffect {
    pub const IDENTITY_MATRIX: [f64; 9] = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];
}
