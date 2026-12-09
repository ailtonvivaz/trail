import Foundation

/// What a scroll did, without the container id: how many swipes, which way, and whether the
/// content ended. Also `ActionBrief.scrolled`.
public struct ScrollMovement: Codable, Hashable, Sendable {
    public let swipes: Int
    public let direction: ScrollDirection
    public let reachedEnd: Bool

    public init(swipes: Int, direction: ScrollDirection, reachedEnd: Bool) {
        self.swipes = swipes
        self.direction = direction
        self.reachedEnd = reachedEnd
    }

    public init(_ outcome: ScrollOutcome) {
        self.init(swipes: outcome.swipes, direction: outcome.direction, reachedEnd: outcome.reachedEnd)
    }
}

/// The brief form of a scroll: the movement and the screen in lines,
/// flat in one object. `element` only when the scroll had a target.
public struct ScrollBrief: Codable, Hashable, Sendable {
    public let swipes: Int
    public let direction: ScrollDirection
    public let reachedEnd: Bool
    public let element: ElementStateBrief?
    public let screen: ScreenBrief?

    public init(
        swipes: Int,
        direction: ScrollDirection,
        reachedEnd: Bool,
        element: ElementStateBrief? = nil,
        screen: ScreenBrief? = nil
    ) {
        self.swipes = swipes
        self.direction = direction
        self.reachedEnd = reachedEnd
        self.element = element
        self.screen = screen
    }

    public init(_ result: ScrollResult, format: PerceptionFormat = .compact) {
        self.init(
            swipes: result.scroll.swipes,
            direction: result.scroll.direction,
            reachedEnd: result.scroll.reachedEnd,
            element: result.element.map(ElementStateBrief.init),
            screen: result.terminalSnapshot.map { ScreenBrief($0, format: format) }
        )
    }

    public var movement: ScrollMovement {
        ScrollMovement(swipes: swipes, direction: direction, reachedEnd: reachedEnd)
    }
}
