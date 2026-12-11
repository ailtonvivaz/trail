import Foundation
import Testing
@testable import TrailRuntime

@Suite("Agent perception projection")
struct AgentPerceptionProjectorTests {
    @Test("removes scaffolding and preserves stable targets without calling it truncation (B6)")
    func semanticProjection() throws {
        let source = try snapshot(nodes: [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .button, label: "Continue"),
            node(index: 2, parent: 0, role: .text, label: "Welcome"),
            node(index: 3, parent: 0, role: .text, label: nil),
        ])

        let result = AgentPerceptionProjector().project(source)

        #expect(result.elements.map(\.role) == [.button, .text])
        #expect(result.elements.map(\.elementID) == ["node-0", "node-1"])
        #expect(result.elements.map(\.index) == [0, 1])
        #expect(result.elements.map(\.parentElementID) == [nil, nil])
        #expect(result.elements[0].stableID == source.elements[1].stableID)
        // Filtering scaffolding on purpose is not a cut: the screen is complete.
        #expect(!result.truncated)
        #expect(result.quality == .complete)
        #expect(result.omittedElementCount == 0)
        #expect(result.truncationReason == nil)
        #expect(result.offscreen == nil)
    }

    @Test("element budget cuts are truncation with their reason and count")
    func elementBudget() throws {
        var nodes = [node(index: 0, parent: nil, role: .application, label: nil)]
        for index in 1 ... 10 {
            nodes.append(node(index: index, parent: 0, role: .button, label: "B\(index)", y: Double(index * 50)))
        }
        let budget = AgentPerceptionProjector.Budget(
            maximumElements: 4,
            maximumEncodedBytes: 64 * 1_024,
            maximumTextCharacters: 80
        )

        let result = AgentPerceptionProjector(budget: budget).project(try snapshot(nodes: nodes))

        #expect(result.elements.count == 4)
        #expect(result.truncated)
        #expect(result.quality == .truncated)
        #expect(result.truncationReason == "element_budget")
        #expect(result.omittedElementCount == 6)
    }

    @Test("over budget, the screen's controls go in before a long run of cells; order stays (A8)")
    func controlsBeforeRepeatedCells() throws {
        // A production app's large grid: hundreds of cells come before the footer's Continue button.
        var nodes = [node(index: 0, parent: nil, role: .application, label: nil)]
        nodes.append(node(index: 1, parent: 0, role: .button, label: "Skip", identifier: "skip", y: 40))
        for index in 2 ... 41 {
            nodes.append(node(
                index: index,
                parent: 0,
                role: .other,
                label: "Seat \(index)",
                identifier: "seat-\(index)",
                y: Double(60 + index * 15)
            ))
        }
        nodes.append(node(index: 42, parent: 0, role: .button, label: "Continue", identifier: "continue", y: 800))
        let budget = AgentPerceptionProjector.Budget(
            maximumElements: 10,
            maximumEncodedBytes: 64 * 1_024,
            maximumTextCharacters: 80
        )

        let result = AgentPerceptionProjector(budget: budget).project(try snapshot(nodes: nodes))
        let identifiers = result.elements.map(\.accessibilityIdentifier)

        #expect(result.elements.count == 10)
        #expect(identifiers.first == "skip")
        #expect(identifiers.last == "continue")
        // The cells fill what is left, from the top, in document order.
        #expect(Array(identifiers.dropFirst().dropLast()) == (2 ... 9).map { "seat-\($0)" })
        #expect(result.elements.map(\.index) == Array(0 ..< 10))
        #expect(result.truncationReason == "element_budget")
        #expect(result.omittedElementCount == 32)
    }

    @Test("when everything fits, nothing is reordered")
    func fitsKeepsDocumentOrder() throws {
        let nodes = [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .text, label: "Title", y: 40),
            node(index: 2, parent: 0, role: .button, label: "Go", y: 100),
            node(index: 3, parent: 0, role: .text, label: "Footer", y: 200),
        ]
        let result = AgentPerceptionProjector().project(try snapshot(nodes: nodes))
        #expect(result.elements.map(\.label) == ["Title", "Go", "Footer"])
        #expect(!result.truncated)
    }

    @Test("enforces element, text, and encoded byte budgets")
    func hardBudgets() throws {
        var nodes = [node(index: 0, parent: nil, role: .application, label: nil)]
        for index in 1 ... 400 {
            nodes.append(node(
                index: index,
                parent: 0,
                role: .button,
                label: "\(index)-" + String(repeating: "🚀", count: 200)
            ))
        }
        let source = try snapshot(nodes: nodes)
        let budget = AgentPerceptionProjector.Budget(
            maximumElements: 32,
            maximumEncodedBytes: 8 * 1_024,
            maximumTextCharacters: 40
        )

        let result = AgentPerceptionProjector(budget: budget).project(source)
        let encoded = try Self.agentWireForm(result)

        #expect(result.elements.count <= 32)
        #expect(encoded.count <= 8 * 1_024)
        // The budget is spent close to the limit, not on a loose estimate.
        #expect(encoded.count > 8 * 1_024 - 600)
        #expect(result.elements.allSatisfy { ($0.label?.count ?? 0) <= 40 })
        #expect(result.omittedElementCount > 0)
        #expect(result.truncationReason == "byte_budget")
    }

    @Test("frames go in tenths of a point and the identity is cut to 16 hex digits")
    func leanWireForm() throws {
        let nodes = [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .button, label: "Go", x: 241.14285714285714, y: 100.57142857142857),
        ]
        let result = AgentPerceptionProjector().project(try snapshot(nodes: nodes))
        let element = try #require(result.elements.first)
        #expect(element.frameInScreenPoints.x == 241.1)
        #expect(element.frameInScreenPoints.y == 100.6)
        // The runtime keeps the canonical identity; the wire form carries its prefix.
        #expect(element.stableID.count == 71)
        let short = AgentPerceptionProjector.agentStableID(element.stableID)
        #expect(short.count == 23)
        #expect(element.stableID.hasPrefix(short))
    }

    /// The agent projection as the daemon sends it from 1.68: no `index`/`depth`, short identity.
    static func agentWireForm(_ snapshot: PerceptionSnapshot) throws -> Data {
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any]
        )
        let elements = try #require(object["elements"] as? [[String: Any]])
        object["elements"] = elements.map { element in
            var lean = element
            lean.removeValue(forKey: "index")
            lean.removeValue(forKey: "depth")
            lean["stableId"] = AgentPerceptionProjector.agentStableID(element["stableId"] as? String ?? "")
            return lean
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test("a source cut keeps its own reason")
    func sourceTruncation() throws {
        let source = try snapshot(
            nodes: [
                node(index: 0, parent: nil, role: .application, label: nil),
                node(index: 1, parent: 0, role: .button, label: "Continue"),
            ],
            truncationReason: "node_limit"
        )

        let result = AgentPerceptionProjector().project(source)

        #expect(result.truncated)
        #expect(result.truncationReason == "source:node_limit")
        #expect(result.omittedElementCount == 0)
    }

    @Test("long text is cut to 80 characters with a mark; identifiers stay whole (B4)")
    func textClipping() throws {
        let long = String(repeating: "a", count: 100)
        let exact = String(repeating: "b", count: 80)
        let longIdentifier = String(repeating: "i", count: 120)
        let source = try snapshot(nodes: [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .button, label: long, identifier: longIdentifier),
            node(index: 2, parent: 0, role: .text, label: exact, y: 300),
        ])

        let result = AgentPerceptionProjector().project(source)
        let clipped = try #require(result.elements.first { $0.role == .button })
        let whole = try #require(result.elements.first { $0.role == .text })

        #expect(clipped.label == String(repeating: "a", count: 79) + "…")
        #expect(clipped.label?.count == 80)
        #expect(clipped.clippedFields == [.label])
        #expect(clipped.accessibilityIdentifier == longIdentifier)
        #expect(whole.label == exact)
        #expect(whole.clippedFields == nil)
        #expect(!result.truncated)
        let json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(clipped)) as? [String: Any]
        )
        #expect(json["clippedFields"] as? [String] == ["label"])
    }

    @Test("off-screen content becomes hints by side, never elements (B3)")
    func offscreenHints() throws {
        // Viewport 393 × 852. Centers: y 20 (on), y 852.3 (on, inside the half point of rounding
        // slack), y 900 (below), y -100 (above), x 500 (right). A centre 8 pt past the edge is below.
        let source = try snapshot(nodes: [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .button, label: "Top", y: 0),
            node(index: 2, parent: 0, role: .text, label: "Edge", y: 832.3),
            node(index: 3, parent: 0, role: .text, label: "Below 1", y: 880),
            node(index: 4, parent: 0, role: .text, label: "Below 2", y: 1_000),
            node(index: 5, parent: 0, role: .text, label: "Below 1", y: 1_200),
            node(index: 6, parent: 0, role: .button, label: nil, y: 1_300),
            node(index: 7, parent: 0, role: .text, label: "Header", y: -120),
            node(index: 8, parent: 0, role: .text, label: "Side", x: 450, y: 100),
        ])

        let result = AgentPerceptionProjector().project(source)

        #expect(result.elements.compactMap(\.label) == ["Top", "Edge"])
        #expect(!result.truncated)
        let hints = try #require(result.offscreen)
        #expect(hints.map(\.side) == [.above, .below, .right])
        let below = try #require(hints.first { $0.side == .below })
        #expect(below.labels == ["Below 1", "Below 2"])
        #expect(below.count == 3)
        #expect(hints.first { $0.side == .above }?.labels == ["Header"])
        #expect(hints.first { $0.side == .right }?.count == 1)
    }

    @Test("off-screen labels are capped at five and cut like element text")
    func offscreenLabelCap() throws {
        var nodes = [node(index: 0, parent: nil, role: .application, label: nil)]
        for index in 1 ... 8 {
            nodes.append(node(
                index: index,
                parent: 0,
                role: .text,
                label: index == 1 ? String(repeating: "x", count: 90) : "Row \(index)",
                y: 900 + Double(index * 50)
            ))
        }

        let result = AgentPerceptionProjector().project(try snapshot(nodes: nodes))
        let below = try #require(result.offscreen?.first)

        #expect(below.count == 8)
        #expect(below.labels.count == 5)
        #expect(below.labels[0] == String(repeating: "x", count: 79) + "…")
    }

    @Test("a query matches the whole text or exactly the cut form the agent saw")
    func clippedMatch() throws {
        let long = "Ao continuar você concorda com os termos de uso e a política de privacidade do app de teste"
        let shown = AgentTextClip.clip(long).text
        #expect(shown.count == 80)
        #expect(AgentTextClip.matches(long, query: long))
        #expect(AgentTextClip.matches(long, query: shown))
        #expect(!AgentTextClip.matches(long, query: String(shown.dropLast())))
        #expect(!AgentTextClip.matches(long, query: "Ao continuar…"))
        #expect(!AgentTextClip.matches("Short…", query: "Short"))
        #expect(AgentTextClip.matches("Short…", query: "Short…"))
        // Decomposed input still matches its precomposed text.
        #expect(AgentTextClip.matches("você", query: "voce\u{0302}"))

        let source = try snapshot(nodes: [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .button, label: long),
        ])
        let projected = AgentPerceptionProjector().project(source)
        let query = try ElementQuery(value: try #require(projected.elements.first?.label))
        let resolved = try ElementQueryResolver.resolve(query, in: source)
        #expect(resolved.element.label == long)
        #expect(resolved.element.stableID == source.elements[1].stableID)
    }

    @Test("system keyboard keys stay out of the element budget; one flag says it is up (B7)")
    func systemKeyboardIsAmbient() throws {
        var nodes = [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .textField, label: "Name", y: 100),
            node(index: 2, parent: 0, role: .keyboard, label: nil, y: 560),
        ]
        let letters = "abcdefghijklmnopqrstuvwxyz".map(String.init)
        for (offset, letter) in letters.enumerated() {
            nodes.append(node(index: 3 + offset, parent: 2, role: .key, label: letter, y: 600))
        }
        // Not a `key`, but inside the keyboard: the globe/next-keyboard button goes too.
        nodes.append(node(index: 29, parent: 2, role: .button, label: "Next keyboard", y: 760))
        // A keypad the app draws itself is content: one-letter buttons outside the keyboard stay.
        nodes.append(node(index: 30, parent: 0, role: .button, label: "1", y: 300))
        let budget = AgentPerceptionProjector.Budget(
            maximumElements: 4,
            maximumEncodedBytes: 64 * 1_024,
            maximumTextCharacters: 80
        )

        let result = AgentPerceptionProjector(budget: budget).project(try snapshot(nodes: nodes))

        #expect(result.elements.compactMap(\.label) == ["Name", "1"])
        #expect(result.keyboardVisible == true)
        #expect(!result.truncated, "Leaving the keyboard out is not a cut.")
        #expect(result.omittedElementCount == 0)
        #expect(result.offscreen == nil)
    }

    @Test("the globe and dictation row beside the keyboard goes too, only in the keyboard's window (B7)")
    func keyboardControlRow() throws {
        let source = try snapshot(nodes: [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .window, label: nil),
            node(index: 2, parent: 1, role: .button, label: "Dictate", identifier: "dictation", y: 100),
            // The globe's words in the app's own window are content.
            node(index: 3, parent: 1, role: .button, label: "Next keyboard", y: 780),
            node(index: 4, parent: 0, role: .window, label: nil),
            node(index: 5, parent: 4, role: .other, label: nil, y: 560),
            node(index: 6, parent: 5, role: .keyboard, label: nil, y: 560),
            node(index: 7, parent: 6, role: .key, label: "q", y: 600),
            node(index: 8, parent: 5, role: .other, label: nil, y: 760),
            // The globe has no system identifier and its label is the device's language: it
            // joins the keyboard by sitting under the keyboard's top edge in the keyboard's window.
            node(index: 9, parent: 8, role: .button, label: "Próximo teclado", identifier: "", y: 780),
            node(index: 10, parent: 8, role: .button, label: "Dictate", identifier: "dictation", y: 780),
            node(index: 11, parent: 4, role: .button, label: "Done", y: 520),
        ])

        let result = AgentPerceptionProjector().project(source)

        // The app's own "dictation" button in its window stays; the accessory "Done" stays.
        #expect(result.elements.compactMap(\.label) == ["Dictate", "Next keyboard", "Done"])
        #expect(result.elements.first?.frameInScreenPoints.y == 100)
        #expect(result.keyboardVisible == true)
    }

    @Test("a keyboard parked below the viewport is not up and leaves no off-screen hint (B7)")
    func parkedKeyboardIsNotShown() throws {
        let source = try snapshot(nodes: [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .button, label: "Done", y: 100),
            node(index: 2, parent: 0, role: .keyboard, label: nil, y: 900),
            node(index: 3, parent: 2, role: .key, label: "q", y: 920),
        ])

        let result = AgentPerceptionProjector().project(source)

        #expect(result.elements.compactMap(\.label) == ["Done"])
        #expect(result.keyboardVisible == false)
        #expect(result.offscreen == nil)
    }

    @Test("with no keyboard in the tree the platform's word stands (Android draws it apart)")
    func keyboardOutsideTheTree() throws {
        let nodes = [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .button, label: "Done", y: 100),
        ]
        for platform in [true, false, nil] as [Bool?] {
            let result = AgentPerceptionProjector().project(try snapshot(nodes: nodes, keyboardVisible: platform))
            #expect(result.keyboardVisible == platform)
        }
    }

    @Test("lean by default; the offscreen layer keeps past-the-screen elements with their side")
    func offscreenLayer() throws {
        let source = try snapshot(nodes: [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .button, label: "Top", y: 0),
            node(index: 2, parent: 0, role: .text, label: "Below", y: 1_000),
            node(index: 3, parent: 0, role: .text, label: "Side", x: 450, y: 100),
        ])

        let lean = AgentPerceptionProjector().project(source)
        #expect(lean.elements.compactMap(\.label) == ["Top"])
        #expect(lean.elements.allSatisfy { $0.offscreen == nil })

        let kept = AgentPerceptionProjector(layers: [.offscreen]).project(source)
        #expect(kept.elements.compactMap(\.label) == ["Top", "Below", "Side"])
        #expect(kept.elements.map(\.offscreen) == [nil, .below, .right])
        #expect(kept.offscreen == nil, "Kept as elements, not repeated as hints.")
    }

    @Test("a control under the keyboard says so; the keyboard layer brings the keys back")
    func coveredAndKeyboardLayer() throws {
        let nodes = [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .textField, label: "Under", x: 1, y: 600),
            node(index: 2, parent: 0, role: .button, label: "Clear", x: 1, y: 100),
            node(index: 3, parent: 0, role: .keyboard, label: nil, x: 0, y: 560),
            node(index: 4, parent: 3, role: .key, label: "q", x: 0, y: 600),
            node(index: 5, parent: 3, role: .key, label: "w", x: 0, y: 620),
        ]
        let source = try snapshot(nodes: nodes)

        let lean = AgentPerceptionProjector().project(source)
        #expect(lean.elements.compactMap(\.label) == ["Under", "Clear"])
        #expect(lean.elements.first { $0.label == "Under" }?.coveredBy == "keyboard")
        #expect(lean.elements.first { $0.label == "Clear" }?.coveredBy == nil)

        let withKeys = AgentPerceptionProjector(layers: [.keyboard]).project(source)
        #expect(withKeys.elements.compactMap(\.label) == ["Under", "Clear", "q", "w"])
        // A key is never covered by the keyboard it belongs to.
        #expect(withKeys.elements.filter { $0.role == .key }.allSatisfy { $0.coveredBy == nil })
    }

    @Test("unlabeled scrollable containers stay in the agent snapshot")
    func preservesUnlabeledScrollView() throws {
        let source = try snapshot(nodes: [
            node(index: 0, parent: nil, role: .application, label: nil),
            node(index: 1, parent: 0, role: .scrollView, label: nil, scrollable: true),
            node(index: 2, parent: 1, role: .button, label: "Continue", y: 100),
            node(index: 3, parent: 0, role: .other, label: nil),
        ])

        let result = AgentPerceptionProjector().project(source)

        #expect(result.elements.map(\.role) == [.scrollView, .button])
        #expect(result.elements.first?.scrollable == true)
    }

    private func snapshot(
        nodes: [PlatformPerceptionNode],
        truncationReason: String? = nil,
        keyboardVisible: Bool? = nil
    ) throws -> PerceptionSnapshot {
        try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: "app.vivaz.sample",
                geometry: try ScreenGeometry(
                    viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 393, height: 852),
                    scale: 3
                ),
                nodes: nodes,
                truncated: truncationReason != nil,
                truncationReason: truncationReason,
                keyboardVisible: keyboardVisible
            ),
            request: PerceptionRequest(applicationID: "app.vivaz.sample"),
            snapshotID: "snapshot-agent",
            deviceID: try DeviceID(
                namespace: .iOSSimulator,
                nativeIdentifier: "agent-device"
            ),
            sessionID: "session-agent",
            generation: 1,
            mutationSequence: 2,
            capturedAtMonotonicNanoseconds: 3
        )
    }

    private func node(
        index: Int,
        parent: Int?,
        role: PerceptionRole,
        label: String?,
        identifier: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        scrollable: Bool? = nil
    ) -> PlatformPerceptionNode {
        PlatformPerceptionNode(
            index: index,
            parentIndex: parent,
            role: role,
            platformRole: role.rawValue,
            accessibilityIdentifier: identifier ?? (role == .button ? "button-\(index)" : nil),
            label: label,
            frameInScreenPoints: try! ScreenRect(
                x: x ?? Double(index % 20),
                y: y ?? Double(index % 40),
                width: 100,
                height: 40
            ),
            enabled: true,
            scrollable: scrollable
        )
    }
}
