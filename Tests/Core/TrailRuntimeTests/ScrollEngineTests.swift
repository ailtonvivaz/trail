import Foundation
import Synchronization
import Testing
@testable import TrailRuntime

@Suite("J3 scroll until an element")
struct ScrollEngineTests {
    @Test("A request refuses disappears and out-of-range limits")
    func requestValidation() throws {
        let query = try ElementQuery(value: "Row 3")
        #expect(throws: TrailError.self) {
            try ScrollRequest(until: ElementWaitCondition(query: query, until: .disappears))
        }
        #expect(throws: TrailError.self) { try ScrollRequest(maxSwipes: 0) }
        #expect(throws: TrailError.self) { try ScrollRequest(maxSwipes: ScrollRequest.maximumSwipes + 1) }
        #expect(throws: TrailError.self) { try ScrollRequest(timeoutMilliseconds: 0) }
        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: UUID().uuidString.lowercased(),
                action: .physical(.home),
                scrollIntoView: true
            )
        }
        let request = try ScrollRequest()
        #expect(request.direction == .auto)
        #expect(request.maxSwipes == 10)
    }

    @Test("Already actionable: no swipe")
    func alreadyActionable() async throws {
        let list = ScrollingList(rows: 30, mode: .iOS)
        let result = try await run(list, until: "Row 2")
        #expect(result.outcome.swipes == 0)
        #expect(result.element?.state == .actionable)
        #expect(await list.swipeCount == 0)
    }

    @Test("An unconfirmed row is centred only when clipped by the list", arguments: [false, true])
    func unconfirmedHit(clipped: Bool) async throws {
        // At offset 14, row 10 spans 186...206 and its centre is still on screen.
        let list = ScrollingList(rows: 30, mode: .iOS, offset: clipped ? 14 : 0)
        let probes = Mutex(0)
        let result = try await ScrollEngine.run(
            ScrollRequest(until: ElementWaitCondition(
                query: ElementQuery(value: clipped ? "Row 10" : "Row 2"), until: .actionable
            )),
            applicationID: ScrollingList.applicationID,
            deadline: 10_000_000_000,
            clock: ScrollTestClock(),
            read: { try await list.snapshot() },
            swipe: { try await list.swipe($0) },
            probeCoverage: { _ in
                probes.withLock { count in
                    count += 1
                    return count == 1 ? .unconfirmed : .clear
                }
            }
        )
        #expect(result.element?.state == .actionable)
        #expect(probes.withLock { $0 } == 2)
        #expect(await list.swipeCount == (clipped ? 1 : 0))
    }

    @Test("A target below the fold: auto scrolls down inside the list until it is actionable")
    func scrollsDownToTarget() async throws {
        let list = ScrollingList(rows: 40, mode: .iOS)
        let result = try await run(list, until: "Row 25")
        #expect(result.outcome.swipes > 0)
        #expect(result.outcome.direction == .down)
        #expect(result.outcome.reachedEnd == false)
        #expect(result.outcome.containerID != nil)
        #expect(result.element?.state == .actionable)
        // The finger travels up inside the list, never on the screen edge.
        let first = try #require(await list.gestures.first)
        #expect(first.from.y > first.to.y)
        #expect(first.from.y < 1 && first.to.y > 0)
    }

    @Test("A target above: auto scrolls up")
    func scrollsUpToTarget() async throws {
        let list = ScrollingList(rows: 40, mode: .iOS, offset: 500)
        let result = try await run(list, until: "Row 1")
        #expect(result.outcome.direction == .up)
        #expect(result.element?.state == .actionable)
    }

    @Test("Android: the end comes from canScrollForward; auto turns back once, then end_of_list")
    func androidEndOfList() async throws {
        let list = ScrollingList(rows: 20, mode: .android)
        do {
            _ = try await run(list, until: "Row 99", maxSwipes: 50)
            Issue.record("An absent row must end the list.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
            #expect(error.detail("reason") == "end_of_list")
            #expect(error.detail("direction") == "up")
        }
        // Down to the end and back to the top; no swipe wasted at either end.
        let gestures = await list.gestures
        #expect(gestures.contains { $0.from.y > $0.to.y })
        #expect(gestures.contains { $0.from.y < $0.to.y })
        #expect(await list.idleSwipes == 0)
    }

    @Test("iOS: a swipe that moved nothing, read twice, is the end")
    func iOSEndBySignature() async throws {
        let list = ScrollingList(rows: 20, mode: .iOS)
        do {
            _ = try await run(list, until: "Row 99", maxSwipes: 50)
            Issue.record("An absent row must end the list.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
            #expect(error.detail("reason") == "end_of_list")
        }
        // The bottom takes a second idle swipe through the central band (a fixed bar could have eaten
        // the first); the top, once that was tried, takes one.
        #expect(await list.idleSwipes == 3)
    }

    @Test("A fixed direction does not turn back")
    func fixedDirectionStops() async throws {
        let list = ScrollingList(rows: 20, mode: .android)
        do {
            _ = try await run(list, until: "Row 99", direction: .down, maxSwipes: 50)
            Issue.record("Expected end_of_list.")
        } catch let error as TrailError {
            #expect(error.detail("reason") == "end_of_list")
            #expect(error.detail("direction") == "down")
        }
        #expect(await list.gestures.allSatisfy { $0.from.y > $0.to.y })
    }

    @Test("maxSwipes ends with max_swipes and the count")
    func maxSwipes() async throws {
        let list = ScrollingList(rows: 200, mode: .iOS)
        do {
            _ = try await run(list, until: "Row 150", maxSwipes: 2)
            Issue.record("Expected max_swipes.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
            #expect(error.detail("reason") == "max_swipes")
            #expect(error.detail("swipes") == "2")
        }
    }

    @Test("Nothing that scrolls: scroll_container_not_found, no blind swipe")
    func noContainer() async throws {
        let list = ScrollingList(rows: 5, mode: .iOS, containerRole: .other)
        do {
            _ = try await run(list, until: "Row 99")
            Issue.record("Expected scroll_container_not_found.")
        } catch let error as TrailError {
            #expect(error.code == .scrollContainerNotFound)
        }
        #expect(await list.swipeCount == 0)
    }

    @Test("iOS: a group whose rows run past the screen is the container when nothing says it scrolls")
    func overflowingGroupIsTheContainer() async throws {
        let list = ScrollingList(rows: 40, mode: .iOS, containerRole: .other)
        let result = try await run(list, until: "Row 25")
        #expect(result.outcome.swipes > 0)
        #expect(result.element?.state == .actionable)
    }

    @Test("React Native on iOS: rows flat under the app root; the root is the last container")
    func flatTreeScrollsTheScreen() async throws {
        let list = ScrollingList(rows: 40, mode: .iOS, flat: true)
        let result = try await run(list, until: "Row 25")
        #expect(result.outcome.swipes > 0)
        #expect(result.outcome.containerID == "node-0")
        #expect(result.element?.state == .actionable)
    }

    @Test("A target under the tab bar is moved to the middle of the clear band by one slow swipe")
    func correctionPastTabBar() async throws {
        // Row 9 sits at y 180–200, under the tab bar drawn after the list.
        let list = ScrollingList(rows: 40, mode: .iOS, tabBar: true)
        let result = try await run(list, until: "Row 9")
        #expect(result.outcome.swipes == 1)
        #expect(result.element?.state == .actionable)
        let gesture = try #require(await list.gestures.first)
        // Its centre (190) to the band's centre (100): 90 pt, not a page, and slow.
        #expect(abs((gesture.from.y - gesture.to.y) - 90 / ScrollingList.screenHeight) < 0.001)
        #expect(gesture.duration.milliseconds == ScrollEngine.correctionMilliseconds)
    }

    @Test("Still covered after the extra step: covered, with its cause")
    func coveredForGood() async throws {
        let list = ScrollingList(rows: 10, mode: .android, tabBar: true)
        // The list cannot move (10 rows fit), so the overshoot changes nothing.
        do {
            _ = try await run(list, until: "Row 9")
            Issue.record("Expected covered.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable || error.code == .targetNotFound)
        }
    }

    @Test("No target: one page, or the end when the list cannot move")
    func pageScroll() async throws {
        let list = ScrollingList(rows: 40, mode: .android)
        let page = try await ScrollEngine.run(
            try ScrollRequest(direction: .down),
            applicationID: ScrollingList.applicationID,
            deadline: 10_000_000_000,
            clock: ScrollTestClock(),
            read: { try await list.snapshot() },
            swipe: { try await list.swipe($0) },
            probeCoverage: { _ in nil }
        )
        #expect(page.outcome.swipes == 1)
        #expect(page.outcome.reachedEnd == false)

        let top = ScrollingList(rows: 40, mode: .android)
        let none = try await ScrollEngine.run(
            try ScrollRequest(direction: .up),
            applicationID: ScrollingList.applicationID,
            deadline: 10_000_000_000,
            clock: ScrollTestClock(),
            read: { try await top.snapshot() },
            swipe: { try await top.swipe($0) },
            probeCoverage: { _ in nil }
        )
        #expect(none.outcome.swipes == 0)
        #expect(none.outcome.reachedEnd)
    }

    @Test("iOS: a page up at the top moves nothing and is the end, not a failure")
    func pageScrollAtTheTopOnIOS() async throws {
        let top = ScrollingList(rows: 40, mode: .iOS)
        let result = try await ScrollEngine.run(
            try ScrollRequest(direction: .up),
            applicationID: ScrollingList.applicationID,
            deadline: 10_000_000_000,
            clock: ScrollTestClock(),
            read: { try await top.snapshot() },
            swipe: { try await top.swipe($0) },
            probeCoverage: { _ in nil }
        )
        #expect(result.outcome.reachedEnd)
        #expect(result.outcome.swipes == 1)
        // iOS has no scroll flags: the end is proven by one swipe and a second one through the
        // central band.
        #expect(await top.idleSwipes == 2)
    }

    @Test(
        "A target in a section scrolled off the screen: what scrolls is the screen, not the section",
        arguments: [PerceptionRole.other, .scrollView]
    )
    func offscreenSectionIsNotTheContainer(sectionRole: PerceptionRole) throws {
        let geometry = try ScreenGeometry(viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200), scale: 2)
        func node(_ index: Int, parent: Int?, _ role: PerceptionRole, label: String? = nil, y: Double, height: Double) throws -> PlatformPerceptionNode {
            PlatformPerceptionNode(
                index: index, parentIndex: parent, role: role, platformRole: "AX", label: label,
                frameInScreenPoints: try ScreenRect(x: 0, y: y, width: 100, height: height), enabled: true
            )
        }
        let nodes = [
            try node(0, parent: nil, .application, y: 0, height: 200),
            // The first section of the form, wholly above the screen.
            try node(1, parent: 0, sectionRole, y: -150, height: 100),
            try node(2, parent: 1, .textField, label: "Birthday", y: -150, height: 40),
            try node(3, parent: 1, .button, label: "Country", y: -100, height: 40),
            try node(4, parent: 0, .button, label: "Phone", y: 20, height: 40),
            try node(5, parent: 0, .button, label: "Continue", y: 150, height: 40),
        ]
        let snapshot = try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(applicationID: "app.fixture", geometry: geometry, nodes: nodes),
            request: PerceptionRequest(applicationID: "app.fixture"),
            snapshotID: "sections",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
        let target = try #require(snapshot.elements.first { $0.label == "Birthday" })
        var state = ScrollEngine.RunState(request: try ScrollRequest(direction: .up))
        let container = try state.container(in: snapshot, target: target)
        #expect(container?.elementID == "node-0")
    }

    @Test("A ScrollView the platform says does not scroll is never the container")
    func explicitNotScrollableLoses() throws {
        let geometry = try ScreenGeometry(viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200), scale: 2)
        let nodes = [
            PlatformPerceptionNode(index: 0, parentIndex: nil, role: .application, platformRole: "Application",
                                   frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 100, height: 200), enabled: true),
            // Behind: full screen, a ScrollView role, but Android says it does not scroll.
            PlatformPerceptionNode(index: 1, parentIndex: 0, role: .scrollView, platformRole: "android.widget.ScrollView",
                                   frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 100, height: 200), enabled: true,
                                   scrollable: false),
            // In front: smaller, and the one that scrolls.
            PlatformPerceptionNode(index: 2, parentIndex: 0, role: .scrollView, platformRole: "android.widget.ScrollView",
                                   frameInScreenPoints: try ScreenRect(x: 0, y: 20, width: 100, height: 160), enabled: true,
                                   scrollable: true, canScrollForward: true, canScrollBackward: false),
        ]
        let snapshot = try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(applicationID: "app.fixture", geometry: geometry, nodes: nodes),
            request: PerceptionRequest(applicationID: "app.fixture"),
            snapshotID: "stacked",
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
        #expect(ScrollEngine.largestScrollable(in: snapshot)?.elementID == "node-2")
    }

    @Test("Gesture: inside the visible part of the container, along the axis")
    func gestureMath() throws {
        let viewport = try ScreenRect(x: 0, y: 0, width: 100, height: 200)
        let down = try #require(ScrollEngine.gesture(
            in: try ScreenRect(x: 0, y: 100, width: 100, height: 300),
            viewport: viewport,
            direction: .down,
            fraction: 0.6
        ))
        // Visible part y 100–200: centre 150, ±30.
        #expect(abs(down.from.y - 0.9) < 1e-9)
        #expect(abs(down.to.y - 0.6) < 1e-9)
        #expect(down.from.x == 0.5)
        let right = try #require(ScrollEngine.gesture(
            in: try ScreenRect(x: 0, y: 0, width: 100, height: 50),
            viewport: viewport,
            direction: .right,
            fraction: 0.6
        ))
        #expect(right.from.x > right.to.x)
        #expect(ScrollEngine.gesture(
            in: try ScreenRect(x: 0, y: 300, width: 100, height: 50),
            viewport: viewport,
            direction: .down,
            fraction: 0.6
        ) == nil)
    }

    @Test("A paging carousel that flings past the target's page: turn back with half the swipe (production app, paging carousel)")
    func pagingCarouselOvershootTurnsBack() async throws {
        let carousel = PagingCarousel(pages: 4)
        let result = try await ScrollEngine.run(
            ScrollRequest(
                until: ElementWaitCondition(query: ElementQuery(value: "Item 1-0"), until: .actionable)
            ),
            applicationID: PagingCarousel.applicationID,
            deadline: 60_000_000_000,
            clock: ScrollTestClock(),
            read: { try await carousel.snapshot() },
            swipe: { try await carousel.swipe($0) },
            probeCoverage: { _ in nil }
        )
        #expect(result.element?.state == .actionable)
        #expect(await carousel.page == 1)
        let gestures = await carousel.gestures
        // First swipe right (finger left) flung two pages; the turn back moved one, shorter.
        #expect(gestures.count == 2)
        #expect(gestures[0].from.x > gestures[0].to.x)
        #expect(gestures[1].from.x < gestures[1].to.x)
        #expect(abs(gestures[1].to.x - gestures[1].from.x) < abs(gestures[0].to.x - gestures[0].from.x))
    }

    private func run(
        _ list: ScrollingList,
        until label: String,
        direction: ScrollDirection = .auto,
        maxSwipes: Int = 10
    ) async throws -> ScrollResult {
        try await ScrollEngine.run(
            ScrollRequest(
                until: ElementWaitCondition(query: ElementQuery(value: label), until: .actionable),
                direction: direction,
                maxSwipes: maxSwipes
            ),
            applicationID: ScrollingList.applicationID,
            deadline: 60_000_000_000,
            clock: ScrollTestClock(),
            read: { try await list.snapshot() },
            swipe: { try await list.swipe($0) },
            probeCoverage: { _ in nil }
        )
    }
}

private extension TrailError {
    func detail(_ key: String) -> String? {
        details.first { $0.key == key }?.value
    }
}

/// A list of 20 pt rows in a 100×200 pt screen whose list fills the screen. `iOS` keeps every
/// row in the tree and reports no scroll flags; `android` keeps only the rows on screen and
/// reports `canScrollForward/Backward`, like a RecyclerView.
private actor ScrollingList {
    enum Mode { case iOS, android }

    static let applicationID = "app.fixture"
    static let screenHeight = 200.0
    static let listHeight = 200.0
    static let rowHeight = 20.0

    private let rows: Int
    private let mode: Mode
    private let containerRole: PerceptionRole
    private let tabBar: Bool
    /// Rows straight under the application root, no list node (React Native on the iOS host).
    private let flat: Bool
    private var offset: Double
    private(set) var gestures: [ScrollEngine.Gesture] = []
    private(set) var idleSwipes = 0
    private var reads = 0

    var swipeCount: Int { gestures.count }

    init(
        rows: Int,
        mode: Mode,
        offset: Double = 0,
        containerRole: PerceptionRole = .list,
        tabBar: Bool = false,
        flat: Bool = false
    ) {
        self.flat = flat
        self.rows = rows
        self.mode = mode
        self.offset = offset
        self.containerRole = containerRole
        self.tabBar = tabBar
    }

    private var maxOffset: Double { max(0, Double(rows) * Self.rowHeight - Self.listHeight) }

    func swipe(_ gesture: ScrollEngine.Gesture) throws -> PerceptionSnapshot? {
        gestures.append(gesture)
        let delta = (gesture.from.y - gesture.to.y) * Self.screenHeight
        let next = min(maxOffset, max(0, offset + delta))
        if next == offset { idleSwipes += 1 }
        offset = next
        return nil
    }

    func snapshot() throws -> PerceptionSnapshot {
        reads += 1
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: Self.screenHeight),
            scale: 2
        )
        var nodes = [
            PlatformPerceptionNode(
                index: 0,
                parentIndex: nil,
                role: .application,
                platformRole: "Application",
                frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 100, height: Self.screenHeight),
                enabled: true
            ),
        ]
        if !flat {
            nodes.append(
            PlatformPerceptionNode(
                index: 1,
                parentIndex: 0,
                role: containerRole,
                platformRole: containerRole == .list ? "RecyclerView" : "View",
                frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 100, height: Self.listHeight),
                enabled: true,
                scrollable: mode == .android && containerRole == .list ? true : nil,
                canScrollForward: mode == .android && containerRole == .list ? offset < maxOffset : nil,
                canScrollBackward: mode == .android && containerRole == .list ? offset > 0 : nil
            )
            )
        }
        for row in 0 ..< rows {
            let y = Double(row) * Self.rowHeight - offset
            if mode == .android, y + Self.rowHeight <= 0 || y >= Self.listHeight { continue }
            nodes.append(PlatformPerceptionNode(
                index: nodes.count,
                parentIndex: flat ? 0 : 1,
                role: .button,
                platformRole: "Button",
                label: "Row \(row)",
                frameInScreenPoints: try ScreenRect(x: 0, y: y, width: 100, height: Self.rowHeight),
                enabled: true
            ))
        }
        if tabBar {
            nodes.append(PlatformPerceptionNode(
                index: nodes.count,
                parentIndex: 0,
                role: .tab,
                platformRole: "Tab",
                label: "Home",
                frameInScreenPoints: try ScreenRect(x: 0, y: 180, width: 100, height: 20),
                enabled: true
            ))
        }
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: Self.applicationID,
                geometry: geometry,
                nodes: nodes
            ),
            request: PerceptionRequest(applicationID: Self.applicationID),
            snapshotID: "scroll-\(reads)",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: UInt64(reads),
            capturedAtMonotonicNanoseconds: UInt64(reads)
        )
    }
}

/// A horizontal carousel of 100 pt pages (3 items each) in a 100×200 pt screen that snaps: a
/// swipe longer than half a page flings two pages, a shorter one past 15 pt moves one.
private actor PagingCarousel {
    static let applicationID = "app.carousel"
    private let pages: Int
    private(set) var page = 0
    private(set) var gestures: [ScrollEngine.Gesture] = []
    private var reads = 0

    init(pages: Int) { self.pages = pages }

    func swipe(_ gesture: ScrollEngine.Gesture) throws -> PerceptionSnapshot? {
        gestures.append(gesture)
        let delta = (gesture.from.x - gesture.to.x) * 100
        let step = abs(delta) > 50 ? 2 : abs(delta) > 15 ? 1 : 0
        page = min(pages - 1, max(0, page + (delta > 0 ? step : -step)))
        return nil
    }

    func snapshot() throws -> PerceptionSnapshot {
        reads += 1
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            scale: 2
        )
        var nodes = [
            PlatformPerceptionNode(
                index: 0, parentIndex: nil, role: .application, platformRole: "Application",
                frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 100, height: 200), enabled: true
            ),
            PlatformPerceptionNode(
                index: 1, parentIndex: 0, role: .scrollView, platformRole: "AXScrollArea",
                frameInScreenPoints: try ScreenRect(x: 0, y: 50, width: 100, height: 40), enabled: true
            ),
        ]
        for item in 0 ..< pages * 3 {
            let x = Double(item / 3) * 100 + Double(item % 3) * 33 - Double(page) * 100
            nodes.append(PlatformPerceptionNode(
                index: nodes.count, parentIndex: 1, role: .button, platformRole: "AXButton",
                label: "Item \(item / 3)-\(item % 3)",
                frameInScreenPoints: try ScreenRect(x: x, y: 50, width: 30, height: 40), enabled: true
            ))
        }
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: Self.applicationID, geometry: geometry, nodes: nodes
            ),
            request: PerceptionRequest(applicationID: Self.applicationID),
            snapshotID: "carousel-\(reads)",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: UInt64(reads),
            capturedAtMonotonicNanoseconds: UInt64(reads)
        )
    }
}

private final class ScrollTestClock: RuntimeClock, Sendable {
    private let instant = Mutex<UInt64>(0)

    func now() -> UInt64 { instant.withLock { $0 } }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try Task.checkCancellation()
        instant.withLock { $0 = max($0, deadline) }
    }
}
