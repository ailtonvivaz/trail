//! Lit-panel settle policy of a foldable simulator: pure, clock-free, fed with hinge samples and
//! display reports, asked for the state at an instant.

use crate::display_report::{IosCoreDeviceBacklight, IosCoreDeviceDisplayReport};

/// The two integrated panels of a foldable, by role.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosFoldPanel {
    /// Lit when the fold is closed.
    Cover,
    /// Lit when the fold is open.
    Inner,
}

impl IosFoldPanel {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Cover => "cover",
            Self::Inner => "inner",
        }
    }
}

/// Which device-type `screenID` plays each role. iPhone Duo: cover `LCD` = 1, inner `LCD-1` = 3
/// (`capabilities.plist` `displays[]`, matching the report's `displayId`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosFoldPanelLayout {
    pub cover_screen_id: i64,
    pub inner_screen_id: i64,
}

impl IosFoldPanelLayout {
    pub const IPHONE_DUO: Self = Self { cover_screen_id: 1, inner_screen_id: 3 };

    pub fn panel(&self, screen_id: Option<i64>) -> Option<IosFoldPanel> {
        match screen_id? {
            id if id == self.cover_screen_id => Some(IosFoldPanel::Cover),
            id if id == self.inner_screen_id => Some(IosFoldPanel::Inner),
            _ => None,
        }
    }

    pub fn screen_id(&self, panel: IosFoldPanel) -> i64 {
        match panel {
            IosFoldPanel::Cover => self.cover_screen_id,
            IosFoldPanel::Inner => self.inner_screen_id,
        }
    }
}

impl Default for IosFoldPanelLayout {
    fn default() -> Self {
        Self::IPHONE_DUO
    }
}

/// Why the lit panel is what it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosLitPanelBasis {
    /// `Display.active`, stable and backlight-consistent, earned the override.
    Reported,
    /// Derived from the resting hinge angle.
    Hinge,
    /// The panel the hinge points to drew a live framebuffer frame during this transition,
    /// confirming it lit before CoreDevice's `Display.active` caught up.
    Drawn,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosLitPanelPending {
    /// The hinge moved within the settle window.
    FoldMoving,
    /// `Display.active` changed and has not been stable for the window, and the hinge implies no
    /// panel.
    DisplayOscillating,
    /// No hinge angle and no usable report yet.
    NoEvidence,
}

/// What the settle machine concludes about the lit panel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosLitPanelState {
    Settled(IosFoldPanel, IosLitPanelBasis),
    Transitioning(IosLitPanelPending),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct IosLitPanelSettlePolicy {
    /// At or below: the fold is closed and the cover is implied. Device Hub's closed pose ≈3°.
    pub closed_at_or_below_degrees: f64,
    /// At or above: the fold is open and the inner panel is implied. Device Hub's open pose ≈130°.
    pub open_at_or_above_degrees: f64,
    /// A sample closer than this to the resting angle is not motion.
    pub still_epsilon_degrees: f64,
    /// How long the hinge and `Display.active` must each hold still to count as settled.
    pub settle_seconds: f64,
    /// How long a panel's own draw stays the lit-panel evidence. CoreDevice caught up within
    /// ~1.5 s of the draw (measured on iPhone Duo); past this the report decides again, so a panel
    /// the guest drew briefly and then left dark is never held forever.
    pub drawn_authority_seconds: f64,
}

impl Default for IosLitPanelSettlePolicy {
    fn default() -> Self {
        Self {
            closed_at_or_below_degrees: 10.0,
            open_at_or_above_degrees: 90.0,
            still_epsilon_degrees: 0.5,
            settle_seconds: 0.6,
            drawn_authority_seconds: 4.0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct ReportedActive {
    panel: Option<IosFoldPanel>,
    backlight_off: bool,
}

/// Implements the rule Device Hub's own plug-in logs (`CoreDevicePopDeviceKitExtension`):
/// - The lit panel derives from the fold angle: closed → cover, open → inner, with hysteresis in
///   between.
/// - `Display.active` overrides it only once it has stopped changing while the fold rests: "The
///   device is oscillating and will not earn the override until it settles."
/// - `Display.active` naming a panel whose backlight reports `off` is ignored: "the device cannot
///   be right. Ignoring it and showing Y from the fold angle."
///
/// During a fold `active` oscillates inner→cover→inner→cover over ~2 s and the outgoing panel's
/// backlight lags (Xcode 27.2), so neither source alone is trusted mid-motion. While it oscillates
/// the fold angle names the panel at once: withholding it until the report held (up to 4 s) left
/// the mirror on a panel that had gone dark, where Device Hub lights the cover within ~0.3 s of a
/// close. The inactive panel's backlight is not used: at rest it can stay `activeOn` indefinitely.
#[derive(Debug, Clone)]
pub struct IosLitPanelSettle {
    pub policy: IosLitPanelSettlePolicy,
    pub layout: IosFoldPanelLayout,
    resting_angle: Option<f64>,
    /// When the hinge last moved beyond `still_epsilon_degrees`.
    fold_moved_at: Option<f64>,
    /// When the current continuous hinge motion began (after rest), so a frame an outgoing panel
    /// drew during a previous transition cannot confirm the next one.
    fold_transition_started_at: Option<f64>,
    hinge_panel: Option<IosFoldPanel>,
    reported: Option<ReportedActive>,
    reported_changed_at: Option<f64>,
    /// When each panel last drew. Both are kept: the outgoing panel may continue drawing after the
    /// incoming one has lit, and must not erase its confirmation while the stream switches.
    cover_drawn_at: Option<f64>,
    inner_drawn_at: Option<f64>,
}

impl Default for IosLitPanelSettle {
    fn default() -> Self {
        Self::new(IosFoldPanelLayout::IPHONE_DUO, IosLitPanelSettlePolicy::default())
    }
}

impl IosLitPanelSettle {
    pub fn new(layout: IosFoldPanelLayout, policy: IosLitPanelSettlePolicy) -> Self {
        Self {
            policy,
            layout,
            resting_angle: None,
            fold_moved_at: None,
            fold_transition_started_at: None,
            hinge_panel: None,
            reported: None,
            reported_changed_at: None,
            cover_drawn_at: None,
            inner_drawn_at: None,
        }
    }

    /// A hinge sample at `time` (seconds, any monotonic origin shared with the other inputs).
    pub fn observe_angle(&mut self, degrees: f64, time: f64) {
        if !degrees.is_finite() {
            return;
        }
        // Within the epsilon the resting angle stays put, so a slow creep still counts.
        let still = self.resting_angle.is_some_and(|rest| (degrees - rest).abs() <= self.policy.still_epsilon_degrees);
        if !still {
            if self.resting_angle.is_some() {
                if self.fold_moved_at.is_none_or(|last| time - last >= self.policy.settle_seconds) {
                    self.fold_transition_started_at = Some(time);
                }
                self.fold_moved_at = Some(time);
            }
            self.resting_angle = Some(degrees);
        }
        if degrees <= self.policy.closed_at_or_below_degrees {
            self.hinge_panel = Some(IosFoldPanel::Cover);
        } else if degrees >= self.policy.open_at_or_above_degrees {
            self.hinge_panel = Some(IosFoldPanel::Inner);
        }
    }

    /// A live framebuffer draw on `panel` at `time` (from SimulatorKit damage on an unselected
    /// panel). Confirms `panel` immediately once the hinge implies it, without waiting for
    /// CoreDevice's lagging `Display.active` report.
    pub fn observe_panel_drawn(&mut self, panel: IosFoldPanel, time: f64) {
        // The outgoing panel keeps drawing for about a second after the other one lit: a cover
        // frame with the hinge open, or an inner frame with it closed, is that panel going dark,
        // never evidence it lit (a quick reversal confirmed it from such a frame).
        if let Some(rest) = self.resting_angle {
            if panel == IosFoldPanel::Cover && rest >= self.policy.open_at_or_above_degrees {
                return;
            }
            if panel == IosFoldPanel::Inner && rest <= self.policy.closed_at_or_below_degrees {
                return;
            }
        }
        match panel {
            IosFoldPanel::Cover => self.cover_drawn_at = Some(time),
            IosFoldPanel::Inner => self.inner_drawn_at = Some(time),
        }
    }

    /// A display report at `time`. A legacy report carries no activity and changes nothing.
    pub fn observe_report(&mut self, report: &IosCoreDeviceDisplayReport, time: f64) {
        let integrated: Vec<_> =
            report.integrated().filter(|display| self.layout.panel(display.screen_id).is_some()).collect();
        if !integrated.iter().any(|display| display.is_active.is_some()) {
            return;
        }
        let laid_out: Vec<_> = integrated.iter().filter(|display| display.is_active == Some(true)).collect();
        let named = if laid_out.len() == 1 { Some(laid_out[0]) } else { None };
        let next = ReportedActive {
            panel: named.and_then(|display| self.layout.panel(display.screen_id)),
            backlight_off: named.is_some_and(|display| display.backlight == Some(IosCoreDeviceBacklight::Off)),
        };
        if next.panel != self.reported.and_then(|reported| reported.panel) {
            self.reported_changed_at = self.reported.map(|_| time);
        }
        self.reported = Some(next);

        // CoreDevice caught up with a drawn panel; normal report tracking takes over. A report that
        // still names the other panel never clears a draw: right after an upright opening
        // CoreDevice repeats the cover as active with the inner backlight off (measured on iPhone
        // Duo, 1.3 s after the inner drew), and clearing on it flipped the stream back to the cover
        // for ~200 ms. Sideways draws, where the guest really keeps the cover lit, never reach this
        // machine (`IosHostFoldController::observe_panel_drawn`).
        match next.panel {
            Some(IosFoldPanel::Cover) => self.cover_drawn_at = None,
            Some(IosFoldPanel::Inner) => self.inner_drawn_at = None,
            None => {}
        }
    }

    /// The panel the readings point at right now, settled or not: the fold angle's, else the
    /// reported one. A read that cannot wait for the fold to rest (it may keep moving under a slow
    /// drag) answers with it.
    pub fn best_known_panel(&self) -> Option<IosFoldPanel> {
        self.hinge_panel.or_else(|| self.reported.and_then(|reported| reported.panel))
    }

    pub fn state(&self, now: f64) -> IosLitPanelState {
        use IosLitPanelState::{Settled, Transitioning};
        if let Some(panel) = self.hinge_panel {
            let drawn_at = match panel {
                IosFoldPanel::Cover => self.cover_drawn_at,
                IosFoldPanel::Inner => self.inner_drawn_at,
            };
            if drawn_at.is_some_and(|at| {
                at >= self.fold_transition_started_at.unwrap_or(f64::NEG_INFINITY)
                    && now - at <= self.policy.drawn_authority_seconds
            }) {
                return Settled(panel, IosLitPanelBasis::Drawn);
            }
        }
        if self.fold_moved_at.is_some_and(|at| now - at < self.policy.settle_seconds) {
            return Transitioning(IosLitPanelPending::FoldMoving);
        }
        let from_hinge = self.hinge_panel.map(|panel| Settled(panel, IosLitPanelBasis::Hinge));
        // A report naming no single panel, or one whose backlight is off, cannot be right.
        let reported_panel =
            self.reported.filter(|reported| !reported.backlight_off).and_then(|reported| reported.panel);
        let Some(reported_panel) = reported_panel else {
            return from_hinge.unwrap_or(Transitioning(IosLitPanelPending::NoEvidence));
        };
        // A folded-shut device cannot keep the inner panel lit: a stale `inner` report from before
        // closing must not override a resting closed hinge.
        // The resting angle, not `hinge_panel`: its hysteresis keeps the cover anywhere up to 90°,
        // where the inner panel can really be lit.
        if self.resting_angle.is_some_and(|rest| rest <= self.policy.closed_at_or_below_degrees)
            && reported_panel == IosFoldPanel::Inner
        {
            return Settled(IosFoldPanel::Cover, IosLitPanelBasis::Hinge);
        }
        if self.reported_changed_at.is_none_or(|at| now - at >= self.policy.settle_seconds) {
            return Settled(reported_panel, IosLitPanelBasis::Reported);
        }
        // The override is withheld while the report is unsettled; the device is shown from the
        // fold angle meanwhile, as Device Hub does.
        from_hinge.unwrap_or(Transitioning(IosLitPanelPending::DisplayOscillating))
    }
}
