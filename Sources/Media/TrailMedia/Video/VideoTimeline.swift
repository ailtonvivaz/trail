import CoreGraphics
import Foundation
import simd

/// A video's timeline as the desktop reads it to export: how the device was held, the turn that
/// brings the lit panel upright and the actions, each at nanoseconds from the video's start. Only
/// the fields the export needs are decoded; a line a crash cut short is skipped.
public struct VideoTimeline: Sendable {
    /// Clockwise quarter turns of the device on screen from `t` (the mirror's `heldQuarterTurns`).
    public typealias Hold = CaptureHold

    /// The turn that brings the recorded buffer upright, from `t`.
    public typealias Upright = CaptureUpright

    /// A recorded action (`CaptureAction`).
    public typealias Action = CaptureAction

    /// A foldable's lit panel from `t`: which one, its reported content rotation and how the
    /// device was held.
    public struct Lit: Sendable, Hashable {
        public let t: UInt64
        public let panel: FoldPanel
        public let contentRotation: Int
        public let holding: String?
    }

    /// A foldable's hinge reading (180 flat open, 0 closed).
    public struct Hinge: Sendable, Hashable {
        public let t: UInt64
        public let degrees: Double
    }

    /// A foldable as the 3D mirror drew it while recording, exactly as drawn.
    public struct View: Sendable {
        public let t: UInt64
        public let hingeAngle: Double
        public let rotation: simd_quatf
        public let foldTurnShare: Double
    }

    public let holds: [Hold]
    public let uprights: [Upright]
    public let actions: [Action]
    public let foldable: Bool
    public var lits: [Lit] = []
    public var hinges: [Hinge] = []
    public var views: [View] = []
    /// Each recorded panel (`panel-N`) and the fold panel it is, told by its buffer's shape.
    public var panels: [String: FoldPanel] = [:]

    public static func read(_ url: URL) -> VideoTimeline {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            MediaLog.render.debug("Video timeline unreadable error=\(error: error)")
            return VideoTimeline(holds: [], uprights: [], actions: [], foldable: false)
        }
        var lits: [Lit] = []
        var hinges: [Hinge] = []
        var views: [View] = []
        var segments: [(panel: String, width: Int, height: Int)] = []
        var nativeSizes: [FoldPanel: (width: Int, height: Int)] = [:]
        let decoder = JSONDecoder()
        var foldable = false
        for line in text.split(separator: "\n") {
            guard let event = try? decoder.decode(Event.self, from: Data(line.utf8)) else { continue }
            switch event.kind {
            case "geometry":
                if (event.geometry?.display?.panelCount ?? 1) > 1 { foldable = true }
                if let display = event.geometry?.display, (display.panelCount ?? 1) > 1, let posture = display.posture {
                    let panel: FoldPanel = posture == "unfolded" ? .inner : .cover
                    if let size = display.nativePixelSize { nativeSizes[panel] = (size.width, size.height) }
                    lits.append(Lit(
                        t: event.t,
                        panel: panel,
                        contentRotation: ((display.contentRotation ?? 0) % 4 + 4) % 4,
                        holding: event.geometry?.devicePhysicalOrientation
                    ))
                }
            case "view":
                if let angle = event.hingeAngleDegrees, let r = event.rotation, r.count == 4, let share = event.foldTurnShare {
                    views.append(View(
                        t: event.t,
                        hingeAngle: angle,
                        rotation: simd_quatf(ix: Float(r[0]), iy: Float(r[1]), iz: Float(r[2]), r: Float(r[3])),
                        foldTurnShare: share
                    ))
                }
            case "fold":
                if let degrees = event.hingeAngleDegrees { hinges.append(Hinge(t: event.t, degrees: degrees)) }
            case "segment":
                if let panel = event.panel, let size = event.pixelSize {
                    segments.append((panel, size.width, size.height))
                }
            default:
                continue
            }
        }
        var panels: [String: FoldPanel] = [:]
        for segment in segments {
            panels[segment.panel] = nativeSizes.first { _, size in
                (size.width == segment.width && size.height == segment.height)
                    || (size.width == segment.height && size.height == segment.width)
            }?.key
        }
        // Holds, upright turns and actions as every host reads them; the rest is a foldable's.
        let base = CaptureTimeline.parse(text)
        var timeline = VideoTimeline(holds: base.holds, uprights: base.uprights, actions: base.actions, foldable: foldable)
        timeline.lits = lits
        timeline.hinges = hinges
        timeline.views = views.sorted { $0.t < $1.t }
        timeline.panels = panels
        return timeline
    }

    /// A single instant (an image Capture): held `heldQuarterTurns` clockwise, its buffer turned
    /// `uprightQuarterTurns` to stand upright.
    public static func still(heldQuarterTurns: Int, uprightQuarterTurns: Int) -> VideoTimeline {
        VideoTimeline(
            holds: [Hold(t: 0, turns: heldQuarterTurns)],
            uprights: [Upright(t: 0, quarterTurns: uprightQuarterTurns)],
            actions: [],
            foldable: false
        )
    }

    /// A foldable at a single instant: its lit panel, hold and hinge reading.
    public static func still(panel: FoldPanel, contentRotation: Int, holding: String?, hingeAngle: Double?) -> VideoTimeline {
        var timeline = VideoTimeline(holds: [], uprights: [], actions: [], foldable: true)
        timeline.lits = [Lit(t: 0, panel: panel, contentRotation: ((contentRotation % 4) + 4) % 4, holding: holding)]
        timeline.hinges = hingeAngle.map { [Hinge(t: 0, degrees: $0)] } ?? []
        return timeline
    }

    public func lit(at t: UInt64) -> Lit? {
        lits.last(where: { $0.t <= t }) ?? lits.first
    }

    /// The content rotation `panel` last reported by `t` (its first report before then); nil
    /// when it was never lit.
    public func contentRotation(of panel: FoldPanel, at t: UInt64) -> ScreenContentRotation? {
        let reports = lits.filter { $0.panel == panel }
        return (reports.last(where: { $0.t <= t }) ?? reports.first)
            .flatMap { ScreenContentRotation(rawValue: $0.contentRotation) }
    }

    /// The hinge at `t`, between readings; without readings (a video from before they were
    /// recorded) the lit panel's rest: flat open for the inner panel, closed for the cover.
    public func hingeAngle(at t: UInt64) -> Double? {
        guard let next = hinges.firstIndex(where: { $0.t > t }) else {
            return hinges.last?.degrees ?? lit(at: t).map { $0.panel == .inner ? 180 : 0 }
        }
        guard next > 0 else { return hinges[next].degrees }
        let a = hinges[next - 1], b = hinges[next]
        // Readings come only on change: a long gap is the hinge at rest, not a slow sweep.
        guard b.t - a.t < 250_000_000 else { return a.degrees }
        return a.degrees + (b.degrees - a.degrees) * Double(t - a.t) / Double(b.t - a.t)
    }

    /// The device held portrait, landscapeRight, upside down or landscapeLeft (`CaptureHold.turns`).
    public static func turns(_ orientation: String) -> Int? {
        CaptureHold.turns(orientation)
    }

    /// Videos from before the turn was recorded with the geometry fall back to the foldable's
    /// reported content rotation, which the hub turns its buffer by.
    public func uprightQuarterTurns(at t: UInt64) -> Int {
        uprights.last(where: { $0.t <= t })?.quarterTurns ?? lit(at: t)?.contentRotation ?? 0
    }

    /// The device's angle on screen at `t`, in degrees (`CaptureHold.angle`).
    public func heldAngle(at t: UInt64, turnSeconds: Double = 0.45) -> Double {
        CaptureHold.angle(holds, at: t, turnSeconds: turnSeconds)
    }

    private struct Event: Decodable {
        struct Geometry: Decodable {
            struct Display: Decodable {
                struct Size: Decodable {
                    let width: Int
                    let height: Int
                }

                let panelCount: Int?
                let posture: String?
                let contentRotation: Int?
                let nativePixelSize: Size?
            }

            let devicePhysicalOrientation: String?
            let display: Display?
        }

        let t: UInt64
        let kind: String
        let geometry: Geometry?
        let hingeAngleDegrees: Double?
        let rotation: [Double]?
        let foldTurnShare: Double?
        let panel: String?
        let pixelSize: Geometry.Display.Size?
    }
}
