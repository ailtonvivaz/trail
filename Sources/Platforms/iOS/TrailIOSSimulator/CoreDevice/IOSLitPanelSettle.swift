import Foundation

/// The two integrated panels of a foldable, by role.
enum IOSFoldPanel: String, Sendable, Equatable {
    /// Lit when the fold is closed.
    case cover
    /// Lit when the fold is open.
    case inner
}

/// Which device-type `screenID` plays each role. iPhone Duo: cover `LCD` = 1, inner `LCD-1` = 3
/// (`capabilities.plist` `displays[]`, matching the report's `displayId`).
struct IOSFoldPanelLayout: Sendable, Equatable {
    let coverScreenID: Int
    let innerScreenID: Int

    static let iPhoneDuo = IOSFoldPanelLayout(coverScreenID: 1, innerScreenID: 3)

    func panel(screenID: Int?) -> IOSFoldPanel? {
        switch screenID {
        case coverScreenID: .cover
        case innerScreenID: .inner
        default: nil
        }
    }

    func screenID(of panel: IOSFoldPanel) -> Int {
        panel == .cover ? coverScreenID : innerScreenID
    }
}

/// What the settle machine concludes about the lit panel.
enum IOSLitPanelState: Sendable, Equatable {
    enum Basis: Sendable, Equatable {
        /// `Display.active`, stable and backlight-consistent, earned the override.
        case reported
        /// Derived from the resting hinge angle.
        case hinge
        /// The panel the hinge points to drew a live framebuffer frame during this transition,
        /// confirming it lit before CoreDevice's `Display.active` caught up.
        case drawn
    }

    enum Pending: Sendable, Equatable {
        /// The hinge moved within the settle window.
        case foldMoving
        /// `Display.active` changed and has not been stable for the window, and the hinge implies
        /// no panel.
        case displayOscillating
        /// No hinge angle and no usable report yet.
        case noEvidence
    }

    case settled(IOSFoldPanel, basis: Basis)
    case transitioning(Pending)
}

/// Lit-panel settle policy of a foldable simulator: pure, clock-free, fed with hinge samples and
/// display reports, asked for the state at an instant.
///
/// Implements the rule Device Hub's own plug-in logs (`CoreDevicePopDeviceKitExtension`):
/// - The lit panel derives from the fold angle (`hingeImpliedPanel`): closed → cover, open →
///   inner, with hysteresis in between.
/// - `Display.active` overrides it only once it has stopped changing while the fold rests: "The
///   device is oscillating and will not earn the override until it settles."
/// - `Display.active` naming a panel whose backlight reports `off` is ignored: "the device cannot
///   be right. Ignoring it and showing Y from the fold angle."
/// During a fold `active` oscillates inner→cover→inner→cover over ~2 s and the outgoing panel's
/// backlight lags (Xcode 27.2), so neither source alone is trusted mid-motion.
/// While it oscillates the fold angle names the panel at once: withholding it until the report
/// held (up to 4 s) left the mirror on a panel that had gone dark, where Device Hub lights the
/// cover within ~0.3 s of a close.
/// The inactive panel's backlight is not used: at rest it can stay `activeOn` indefinitely.
struct IOSLitPanelSettle: Sendable {
    struct Policy: Sendable, Equatable {
        /// At or below: the fold is closed and the cover is implied. Device Hub's closed pose ≈3°.
        var closedAtOrBelowDegrees = 10.0
        /// At or above: the fold is open and the inner panel is implied. Device Hub's open pose ≈130°.
        var openAtOrAboveDegrees = 90.0
        /// A sample closer than this to the resting angle is not motion.
        var stillEpsilonDegrees = 0.5
        /// How long the hinge and `Display.active` must each hold still to count as settled.
        var settleSeconds: TimeInterval = 0.6
        /// How long a panel's own draw stays the lit-panel evidence. CoreDevice caught up within
        /// ~1.5 s of the draw (measured on iPhone Duo); past this the report decides
        /// again, so a panel the guest drew briefly and then left dark is never held forever.
        var drawnAuthoritySeconds: TimeInterval = 4
    }

    private struct ReportedActive: Equatable {
        let panel: IOSFoldPanel?
        let backlightOff: Bool
    }

    private struct DrawnPanel: Equatable {
        let panel: IOSFoldPanel
        let at: TimeInterval
    }

    let policy: Policy
    let layout: IOSFoldPanelLayout

    private var restingAngle: Double?
    /// When the hinge last moved beyond `stillEpsilonDegrees`.
    private var foldMovedAt: TimeInterval?
    /// When the current continuous hinge motion began (after rest), so a frame an outgoing panel
    /// drew during a previous transition cannot confirm the next one.
    private var foldTransitionStartedAt: TimeInterval?
    private var hingePanel: IOSFoldPanel?
    private var reported: ReportedActive?
    private var reportedChangedAt: TimeInterval?
    /// Keep both panels independently: the outgoing panel may continue drawing after the incoming
    /// one has lit, and must not erase its confirmation while the stream switches.
    private var coverDrawn: DrawnPanel?
    private var innerDrawn: DrawnPanel?

    init(layout: IOSFoldPanelLayout = .iPhoneDuo, policy: Policy = .init()) {
        self.layout = layout
        self.policy = policy
    }

    /// A hinge sample at `time` (seconds, any monotonic origin shared with the other inputs).
    mutating func observe(angleDegrees: Double, at time: TimeInterval) {
        guard angleDegrees.isFinite else { return }
        if let restingAngle, abs(angleDegrees - restingAngle) <= policy.stillEpsilonDegrees {
            // Within the epsilon the resting angle stays put, so a slow creep still counts.
        } else {
            if restingAngle != nil {
                if let lastMove = foldMovedAt {
                    if time - lastMove >= policy.settleSeconds {
                        foldTransitionStartedAt = time
                    }
                } else {
                    foldTransitionStartedAt = time
                }
                foldMovedAt = time
            }
            restingAngle = angleDegrees
        }
        if angleDegrees <= policy.closedAtOrBelowDegrees {
            hingePanel = .cover
        } else if angleDegrees >= policy.openAtOrAboveDegrees {
            hingePanel = .inner
        }
    }

    /// A live framebuffer draw on `panel` at `time` (from SimulatorKit damage on an unselected
    /// panel). Confirms `panel` immediately once the hinge implies it, without waiting for
    /// CoreDevice's lagging `Display.active` report.
    mutating func observe(panelDrawn panel: IOSFoldPanel, at time: TimeInterval) {
        // The outgoing panel keeps drawing for about a second after the other one lit: a cover
        // frame with the hinge open, or an inner frame with it closed, is that panel going dark,
        // never evidence it lit (a quick reversal confirmed it from such a frame).
        if let restingAngle {
            if panel == .cover, restingAngle >= policy.openAtOrAboveDegrees { return }
            if panel == .inner, restingAngle <= policy.closedAtOrBelowDegrees { return }
        }
        let drawn = DrawnPanel(panel: panel, at: time)
        switch panel {
        case .cover: coverDrawn = drawn
        case .inner: innerDrawn = drawn
        }
    }

    /// A display report at `time`. A legacy report carries no activity and changes nothing.
    mutating func observe(report: IOSCoreDeviceDisplayReport, at time: TimeInterval) {
        let integrated = report.integrated.filter { layout.panel(screenID: $0.screenID) != nil }
        let laidOut = integrated.filter { $0.isActive == true }
        guard integrated.contains(where: { $0.isActive != nil }) else { return }
        let named = laidOut.count == 1 ? laidOut[0] : nil
        let next = ReportedActive(
            panel: named.flatMap { layout.panel(screenID: $0.screenID) },
            backlightOff: named?.backlight == .off
        )
        if next.panel != reported?.panel {
            reportedChangedAt = reported == nil ? nil : time
        }
        reported = next

        // CoreDevice caught up with a drawn panel; normal report tracking takes over. A report that
        // still names the other panel never clears a draw: right after an upright opening
        // CoreDevice repeats the cover as active with the inner backlight off (measured
        // on iPhone Duo, 1.3 s after the inner drew), and clearing on it flipped the stream back to
        // the cover for ~200 ms. Sideways draws, where the guest really keeps the cover lit, never
        // reach this machine (`IOSHostFoldController.observePanelDrawn`).
        for drawn in [coverDrawn, innerDrawn].compactMap({ $0 }) where next.panel == drawn.panel {
            clearDrawn(drawn.panel)
        }
    }

    private mutating func clearDrawn(_ panel: IOSFoldPanel) {
        switch panel {
        case .cover: coverDrawn = nil
        case .inner: innerDrawn = nil
        }
    }

    /// The panel the readings point at right now, settled or not: the fold angle's, else the
    /// reported one. A read that cannot wait for the fold to rest (it may keep moving under a
    /// slow drag) answers with it.
    var bestKnownPanel: IOSFoldPanel? {
        hingePanel ?? reported?.panel
    }

    func state(at now: TimeInterval) -> IOSLitPanelState {
        if let hingePanel, let drawn = hingePanel == .cover ? coverDrawn : innerDrawn,
           drawn.at >= (foldTransitionStartedAt ?? -.infinity),
           now - drawn.at <= policy.drawnAuthoritySeconds
        {
            return .settled(hingePanel, basis: .drawn)
        }
        if let foldMovedAt, now - foldMovedAt < policy.settleSeconds {
            return .transitioning(.foldMoving)
        }
        let fromHinge = hingePanel.map { IOSLitPanelState.settled($0, basis: .hinge) }
        // A report naming no single panel, or one whose backlight is off, cannot be right.
        guard let reported, let reportedPanel = reported.panel, !reported.backlightOff else {
            return fromHinge ?? .transitioning(.noEvidence)
        }
        // A folded-shut device cannot keep the inner panel lit: a stale `inner` report from before
        // closing must not override a resting closed hinge.
        // The resting angle, not `hingePanel`: its hysteresis keeps `.cover` anywhere up to 90°,
        // where the inner panel can really be lit.
        if let restingAngle, restingAngle <= policy.closedAtOrBelowDegrees, reportedPanel == .inner {
            return .settled(.cover, basis: .hinge)
        }
        guard let reportedChangedAt, now - reportedChangedAt < policy.settleSeconds else {
            return .settled(reportedPanel, basis: .reported)
        }
        // The override is withheld while the report is unsettled; the device is shown from the
        // fold angle meanwhile, as Device Hub does.
        return fromHinge ?? .transitioning(.displayOscillating)
    }
}
