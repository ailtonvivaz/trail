import CoreGraphics
import Foundation
import simd

/// A video's timeline as the desktop reads it to export: how the device was held, the turn that
/// brings the lit panel upright and the actions, each at nanoseconds from the video's start. Only
/// the fields the export needs are decoded; a line a crash cut short is skipped.
public struct VideoTimeline: Sendable {
    public struct Hold: Sendable, Hashable {
        public let t: UInt64
        /// Clockwise quarter turns of the device on screen (the mirror's `heldQuarterTurns`).
        public let turns: Int
    }

    public struct Upright: Sendable, Hashable {
        public let t: UInt64
        public let quarterTurns: Int
    }

    public struct Action: Sendable, Hashable {
        public struct Point: Sendable, Hashable {
            public let x: Double
            public let y: Double
            public let ms: UInt64
        }

        public let t: UInt64
        public let name: String
        public let driver: String
        public let points: [Point]
        public let durationMilliseconds: UInt64
    }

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
        var holds: [Hold] = []
        var uprights: [Upright] = []
        var actions: [Action] = []
        var foldable = false
        for line in text.split(separator: "\n") {
            guard let event = try? decoder.decode(Event.self, from: Data(line.utf8)) else { continue }
            switch event.kind {
            case "geometry":
                if (event.geometry?.display?.panelCount ?? 1) > 1 { foldable = true }
                if let turns = event.geometry?.devicePhysicalOrientation.flatMap(Self.turns) {
                    if holds.last?.turns != turns { holds.append(Hold(t: event.t, turns: turns)) }
                }
                if let quarterTurns = event.uprightQuarterTurns {
                    uprights.append(Upright(t: event.t, quarterTurns: ((quarterTurns % 4) + 4) % 4))
                }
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
            case "action":
                guard let action = event.action else { continue }
                let length = max(action.durationMilliseconds ?? 0, action.points.last?.ms ?? 0)
                guard action.points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) && $0.ms <= length }) else {
                    MediaLog.render.debug("Invalid touch path in video timeline, skipping trail")
                    continue
                }
                actions.append(Action(
                    t: event.t,
                    name: action.name,
                    driver: action.driver,
                    points: action.points.map { .init(x: $0.x, y: $0.y, ms: $0.ms) },
                    durationMilliseconds: action.durationMilliseconds ?? 0
                ))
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
        var timeline = VideoTimeline(holds: holds, uprights: uprights, actions: actions, foldable: foldable)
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

    /// The device held portrait, landscapeRight, upside down or landscapeLeft, as the mirror turns
    /// it; flat or unknown keeps the last hold.
    public static func turns(_ orientation: String) -> Int? {
        switch orientation {
        case "portrait": 0
        case "landscapeRight": 1
        case "portraitUpsideDown": 2
        case "landscapeLeft": 3
        default: nil
        }
    }

    /// Videos from before the turn was recorded with the geometry fall back to the foldable's
    /// reported content rotation, which the hub turns its buffer by.
    public func uprightQuarterTurns(at t: UInt64) -> Int {
        uprights.last(where: { $0.t <= t })?.quarterTurns ?? lit(at: t)?.contentRotation ?? 0
    }

    public static let turnSeconds = 0.45

    /// The device's angle on screen at `t`, in degrees: a change of hold turns the short way over
    /// `turnSeconds` with the mirror's easing, as `HeldDeviceView` does live.
    public func heldAngle(at t: UInt64, turnSeconds: Double = VideoTimeline.turnSeconds) -> Double {
        guard var angle = holds.first.map({ Double($0.turns) * 90 }) else { return 0 }
        var previous = holds.first!.turns
        for hold in holds.dropFirst() {
            guard hold.t <= t else { break }
            let delta = (hold.turns - previous + 4) % 4 == 3 ? -1 : (hold.turns - previous + 4) % 4
            let start = angle
            let end = angle + Double(delta) * 90
            let progress = min(1, Double(t - hold.t) / 1_000_000_000 / turnSeconds)
            angle = start + (end - start) * Self.smooth(progress)
            if progress < 1 { return angle }
            angle = end
            previous = hold.turns
        }
        return angle
    }

    /// Ease in and out, close to SwiftUI's `.smooth`.
    private static func smooth(_ x: Double) -> Double {
        x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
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

        struct ActionEvent: Decodable {
            struct Point: Decodable {
                let x: Double
                let y: Double
                let ms: UInt64
            }

            let name: String
            let driver: String
            let points: [Point]
            let durationMilliseconds: UInt64?
        }

        let t: UInt64
        let kind: String
        let geometry: Geometry?
        let uprightQuarterTurns: Int?
        let action: ActionEvent?
        let hingeAngleDegrees: Double?
        let rotation: [Double]?
        let foldTurnShare: Double?
        let panel: String?
        let pixelSize: Geometry.Display.Size?
    }
}
