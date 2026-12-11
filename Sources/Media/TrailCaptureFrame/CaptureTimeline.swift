import Foundation

/// A recorded action (a tap, a swipe) as the timeline keeps it: when it started, its path in
/// upright normalized points with milliseconds from its start, and how long the finger was down.
public struct CaptureAction: Sendable, Hashable {
    public struct Point: Sendable, Hashable {
        public let x: Double
        public let y: Double
        public let ms: UInt64

        public init(x: Double, y: Double, ms: UInt64) {
            self.x = x
            self.y = y
            self.ms = ms
        }
    }

    public let t: UInt64
    public let name: String
    public let driver: String
    public let points: [Point]
    public let durationMilliseconds: UInt64

    public init(t: UInt64, name: String, driver: String, points: [Point], durationMilliseconds: UInt64) {
        self.t = t
        self.name = name
        self.driver = driver
        self.points = points
        self.durationMilliseconds = durationMilliseconds
    }

    /// From the finger going down to it lifting.
    public var lengthNanoseconds: UInt64 {
        max(durationMilliseconds, points.last?.ms ?? 0) * 1_000_000
    }
}

/// The turn that brings the recorded buffer upright, from `t`.
public struct CaptureUpright: Sendable, Hashable {
    public let t: UInt64
    public let quarterTurns: Int

    public init(t: UInt64, quarterTurns: Int) {
        self.t = t
        self.quarterTurns = quarterTurns
    }
}

/// What a framed video is drawn from in a video's `timeline.jsonl`, read the same on every host: how
/// the device was held, the turn that stands the buffer upright, and the actions. A line a crash cut
/// short is skipped. (A foldable's panels and views are TrailMedia's, on the Mac.)
public struct CaptureTimeline: Sendable {
    public let holds: [CaptureHold]
    public let uprights: [CaptureUpright]
    public let actions: [CaptureAction]

    public init(holds: [CaptureHold], uprights: [CaptureUpright], actions: [CaptureAction]) {
        self.holds = holds
        self.uprights = uprights
        self.actions = actions
    }

    public static func read(_ url: URL) -> CaptureTimeline {
        do {
            return parse(try String(contentsOf: url, encoding: .utf8))
        } catch {
            CaptureFrameLog.render.debug("Video timeline unreadable", ["error": .error(error)])
            return CaptureTimeline(holds: [], uprights: [], actions: [])
        }
    }

    public static func parse(_ text: String) -> CaptureTimeline {
        let decoder = JSONDecoder()
        var holds: [CaptureHold] = []
        var uprights: [CaptureUpright] = []
        var actions: [CaptureAction] = []
        for line in text.split(separator: "\n") {
            guard let event = try? decoder.decode(Event.self, from: Data(line.utf8)) else { continue }
            switch event.kind {
            case "geometry":
                if let turns = event.geometry?.devicePhysicalOrientation.flatMap(CaptureHold.turns),
                   holds.last?.turns != turns
                {
                    holds.append(CaptureHold(t: event.t, turns: turns))
                }
                if let quarterTurns = event.uprightQuarterTurns {
                    uprights.append(CaptureUpright(t: event.t, quarterTurns: ((quarterTurns % 4) + 4) % 4))
                }
            case "action":
                guard let action = event.action else { continue }
                actions.append(CaptureAction(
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
        return CaptureTimeline(holds: holds, uprights: uprights, actions: actions)
    }

    /// The upright turn in force at `t`, or `fallback` (a foldable's reported content rotation)
    /// before the first one.
    public func uprightQuarterTurns(at t: UInt64, fallback: Int = 0) -> Int {
        uprights.last(where: { $0.t <= t })?.quarterTurns ?? fallback
    }

    private struct Event: Decodable {
        struct Geometry: Decodable {
            let devicePhysicalOrientation: String?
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
    }
}
