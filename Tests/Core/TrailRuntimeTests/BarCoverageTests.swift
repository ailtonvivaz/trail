import Testing
@testable import TrailRuntime

/// Bars of fixed chrome, the strict on-screen rule and the scroll's geometric correction The fixture mirrors the native sample's Fixtures tab as the iOS
/// 27.2 host tree reads it on an iPhone 17 Pro (402×874 pt): a title bar group listed before the
/// content it is drawn over, rows wrapped in nested groups, sections with no children, and a tab
/// bar container after the content.
@Suite("Bars of fixed chrome")
struct BarCoverageTests {
    private struct Node {
        var parent: Int?
        var role: PerceptionRole = .other
        var identifier: String?
        var label: String?
        var frame: (Double, Double, Double, Double)
    }

    private static let viewport = (width: 402.0, height: 874.0)

    /// Indices in the fixture (platform index = position).
    private enum At {
        static let titleBar = 2
        static let content = 5
        static let entry = 9
        static let textFill = 11
        static let tabBar = 13
    }

    /// The sample after the list scrolled: `multi-touch.entry` under the inline title bar.
    private static func fixture(
        entry: (Double, Double, Double, Double) = (16, 83.7, 370, 52),
        extra: [Node] = []
    ) -> [Node] {
        [
            Node(parent: nil, role: .application, frame: (0, 0, 402, 874)),
            Node(parent: 0, frame: (0, 0, 402, 874)),
            Node(parent: 1, identifier: "Fixtures", frame: (0, 62, 402, 54)),
            Node(parent: 2, role: .text, label: "Fixtures", frame: (16, 73.7, 64.3, 20.7)),
            Node(parent: 2, role: .button, identifier: "sample.reset-all", label: "Reset all", frame: (345, 66, 37, 36)),
            Node(parent: 1, identifier: "fixtures.screen", frame: (0, 0, 402, 874)),
            // A section: wider than the screen, no children (its rows are its siblings).
            Node(parent: 5, frame: (-16, -8.7, 434, 474)),
            Node(parent: 5, frame: (entry.0, entry.1, entry.2, entry.3)),
            Node(parent: 7, frame: (entry.0, entry.1, entry.2, entry.3)),
            Node(parent: 8, role: .button, identifier: "multi-touch.entry", label: "Multi-touch",
                 frame: entry),
            Node(parent: 5, frame: (16, 300, 370, 52)),
            Node(parent: 10, role: .button, identifier: "text-fill.entry", label: "Text fill", frame: (16, 300, 370, 52)),
            Node(parent: 5, role: .button, identifier: "far.entry", label: "Far", frame: (16, 1200, 370, 52)),
            Node(parent: 1, label: "Tab Bar", frame: (0, 791, 402, 83)),
            Node(parent: 13, role: .tab, identifier: "tab.journeys", label: "Journeys", frame: (25, 795, 100, 54)),
            Node(parent: 13, role: .tab, identifier: "tab.fixtures", label: "Fixtures", frame: (193, 795, 100, 54)),
        ] + extra
    }

    private static func snapshot(_ nodes: [Node]) throws -> PerceptionSnapshot {
        let applicationID = "com.trail.sample.nativeios"
        let platform = try nodes.enumerated().map { index, node in
            PlatformPerceptionNode(
                index: index,
                parentIndex: node.parent,
                role: node.role,
                platformRole: node.role == .button ? "AXButton" : node.role == .tab ? "AXRadioButton" : "AXGroup",
                accessibilityIdentifier: node.identifier,
                label: node.label,
                frameInScreenPoints: try ScreenRect(x: node.frame.0, y: node.frame.1, width: node.frame.2, height: node.frame.3),
                enabled: true
            )
        }
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: applicationID,
                geometry: try ScreenGeometry(
                    viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: viewport.width, height: viewport.height),
                    scale: 3
                ),
                nodes: platform
            ),
            request: PerceptionRequest(applicationID: applicationID),
            snapshotID: "bars",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
    }

    private static func refusal(_ identifier: String, in snapshot: PerceptionSnapshot) -> TrailError? {
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: identifier), in: snapshot)
            return nil
        } catch let error as TrailError {
            return error
        } catch {
            return nil
        }
    }

    private static func detail(_ error: TrailError?, _ key: String) -> String? {
        error?.details.first { $0.key == key }?.value
    }

    // MARK: Which elements are bars

    @Test("The title bar and the tab bar container are bars; row wrappers and sections are not")
    func barsAreFixedChrome() throws {
        let snapshot = try Self.snapshot(Self.fixture())
        let items = ElementQueryResolver.coverageItems(in: snapshot)
        #expect(items[At.titleBar].bar)
        #expect(items[At.tabBar].bar)
        // Wrapped twice around the entry, inside content whose children run past the screen.
        #expect(!items[7].bar)
        #expect(!items[8].bar)
        // A section holds nothing of its own.
        #expect(!items[6].bar)
        // The content itself spans the screen: not a band.
        #expect(!items[At.content].bar)
    }

    @Test("A bar covers through to its edge: the status bar strip above the title bar, the home strip under the tab bar")
    func barReachesItsEdge() throws {
        let viewport = try ScreenRect(x: 0, y: 0, width: 402, height: 874)
        let top = CoverageRule.edgeFrame(of: try ScreenRect(x: 0, y: 62, width: 402, height: 54), in: viewport)
        #expect(top.y == 0)
        #expect(top.height == 116)
        let bottom = CoverageRule.edgeFrame(of: try ScreenRect(x: 0, y: 791, width: 402, height: 60), in: viewport)
        #expect(bottom.y == 791)
        #expect(bottom.height == 83)
    }

    // MARK: T1: a row scrolled under the title bar

    @Test("T1: a row under the title bar listed before it is covered by the bar")
    func rowUnderTitleBarIsCovered() throws {
        let snapshot = try Self.snapshot(Self.fixture())
        let error = Self.refusal("multi-touch.entry", in: snapshot)
        #expect(Self.detail(error, "reason") == TapRefusalReason.covered)
        #expect(Self.detail(error, "cause") == "Fixtures")
        #expect(Self.detail(error, "coveringElementId") == "node-\(At.titleBar)")
        // The snapshot says the same.
        let covers = ElementQueryResolver.covers(in: snapshot, of: ["node-\(At.entry)"])
        #expect(covers["node-\(At.entry)"] == "Fixtures")
    }

    @Test("A row under the status bar strip above the title bar is covered by the bar")
    func rowUnderStatusBarIsCovered() throws {
        let snapshot = try Self.snapshot(Self.fixture(entry: (16, 20, 370, 30)))
        #expect(Self.detail(Self.refusal("multi-touch.entry", in: snapshot), "reason") == TapRefusalReason.covered)
    }

    @Test("The bar's own control is never covered by the row scrolled under the bar")
    func barControlStaysTappable() throws {
        // The entry (later in the tree, acting) holds the Reset button's point: y 84 inside 83.7–135.7.
        let snapshot = try Self.snapshot(Self.fixture())
        #expect(Self.refusal("sample.reset-all", in: snapshot) == nil)
        #expect(Self.refusal("text-fill.entry", in: snapshot) == nil)
    }

    @Test("Content cut right below the title bar still runs on past it: a row reported under the bar is covered")
    func contentCutBelowBar() throws {
        var nodes = Self.fixture()
        nodes[At.content].frame = (0, 116, 402, 758)
        let snapshot = try Self.snapshot(nodes)
        #expect(Self.detail(Self.refusal("multi-touch.entry", in: snapshot), "cause") == "Fixtures")
    }

    @Test("A smaller branch beside the title bar (a toast) is not under it")
    func toastBesideBarIsNotCovered() throws {
        let snapshot = try Self.snapshot(Self.fixture(extra: [
            Node(parent: 1, frame: (100, 70, 200, 30)),
            Node(parent: 16, role: .button, identifier: "toast.action", label: "Undo", frame: (100, 70, 200, 30)),
        ]))
        #expect(Self.refusal("toast.action", in: snapshot) == nil)
    }

    // MARK: T2: a row past the bottom edge, under the tab bar

    @Test("T2: a row whose centre lies 2 pt past the bottom edge is off screen, listed and refused as such")
    func rowPastBottomEdgeIsOffscreen() throws {
        let snapshot = try Self.snapshot(Self.fixture(entry: (16, 850, 370, 52)))
        let error = Self.refusal("multi-touch.entry", in: snapshot)
        #expect(Self.detail(error, "reason") == TapRefusalReason.notHittable)
        #expect(Self.detail(error, "cause") == "offscreen")
        #expect(Self.detail(error, "y") == "1.002")
        let frame = try ScreenRect(x: 16, y: 850, width: 370, height: 52)
        let viewport = try ScreenRect(x: 0, y: 0, width: 402, height: 874)
        #expect(AgentPerceptionProjector.placement(of: frame, in: viewport) == .offscreen(.below))
    }

    @Test("A row whose centre lies in the strip under the floating tab bar is covered by the tab bar")
    func rowInHomeStripIsCovered() throws {
        // Centre y 860: under the container (791–874), below the tabs' own row (795–849).
        let snapshot = try Self.snapshot(Self.fixture(entry: (16, 846, 370, 28)))
        let error = Self.refusal("multi-touch.entry", in: snapshot)
        #expect(Self.detail(error, "reason") == TapRefusalReason.covered)
        #expect(Self.detail(error, "cause") == "tab bar")
    }

    @Test("Half a point of rounding slack, no more")
    func onScreenSlack() throws {
        let viewport = try ScreenRect(x: 0, y: 0, width: 402, height: 874)
        // Centre 874.4: rounding.
        #expect(AgentPerceptionProjector.placement(of: try ScreenRect(x: 0, y: 864.4, width: 402, height: 20), in: viewport) == .onScreen)
        // Centre 875: past the edge.
        #expect(AgentPerceptionProjector.placement(of: try ScreenRect(x: 0, y: 865, width: 402, height: 20), in: viewport) == .offscreen(.below))
        #expect(AgentPerceptionProjector.placement(of: try ScreenPoint(x: 10, y: -1), in: viewport) == .offscreen(.above))
    }

    // MARK: Scroll correction

    @Test("The clear band runs from the title bar's bottom to the tab bar's top")
    func clearBandBetweenBars() throws {
        let snapshot = try Self.snapshot(Self.fixture())
        let elements = snapshot.elements
        let band = try #require(ScrollEngine.clearBand(
            in: snapshot,
            container: elements[At.content],
            target: elements[At.entry]
        ))
        #expect(band.minY == 116)
        #expect(band.maxY == 791)
        #expect(!band.holds(elements[At.entry].frameInScreenPoints, axis: .vertical))
        #expect(band.holds(elements[At.textFill].frameInScreenPoints, axis: .vertical))
    }

    @Test("Correction: a slow swipe inside the band that moves the target's centre to the band's centre")
    func correctionMath() throws {
        let viewport = try ScreenRect(x: 0, y: 0, width: 402, height: 874)
        let band = ScrollEngine.ClearBand(minX: 0, minY: 116, maxX: 402, maxY: 791)
        // Under the title bar: centre 109.7, band centre 453.5 → the finger travels 343.8 down.
        let down = try #require(ScrollEngine.correction(
            for: try ScreenRect(x: 16, y: 83.7, width: 370, height: 52),
            band: band,
            axis: .vertical,
            viewport: viewport
        ))
        #expect(abs((down.to.y - down.from.y) * 874 - 343.8) < 0.01)
        #expect(down.from.y * 874 >= 116 && down.to.y * 874 <= 791)
        #expect(down.duration.milliseconds == ScrollEngine.correctionMilliseconds)
        // Far below: the travel is capped to 80% of the band, still inside it.
        let capped = try #require(ScrollEngine.correction(
            for: try ScreenRect(x: 16, y: 2000, width: 370, height: 52),
            band: band,
            axis: .vertical,
            viewport: viewport
        ))
        #expect(abs((capped.from.y - capped.to.y) * 874 - 0.8 * 675) < 0.01)
        #expect(capped.to.y * 874 >= 116 && capped.from.y * 874 <= 791)
        // Already at the centre: nothing to correct.
        #expect(ScrollEngine.correction(
            for: try ScreenRect(x: 16, y: 427.5, width: 370, height: 52),
            band: band,
            axis: .vertical,
            viewport: viewport
        ) == nil)
    }
}
