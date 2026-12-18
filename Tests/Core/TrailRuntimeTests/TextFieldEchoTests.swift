import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Fill input model")
struct FillInputModelTests {
    private static let actionID = "00000000-0000-0000-0000-000000000001"

    @Test("A fill may be empty (the clear); a type may not")
    func emptyText() throws {
        let application = try ApplicationTarget(identifier: "app.vivaz.sample")
        let query = try ElementQuery(accessibilityIdentifier: "field")
        let clear = try InputActionRequest(
            actionID: Self.actionID,
            action: .element(.fill(application: application, query: query, text: ""))
        )
        #expect(clear.action.summary.kind == .fill)
        #expect(clear.action.summary.scope == .element)
        #expect(clear.action.summary.textUTF8ByteCount == 0)
        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: Self.actionID,
                action: .element(.type(application: application, query: query, text: ""))
            )
        }
        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: Self.actionID,
                action: .element(.fill(
                    application: application,
                    query: query,
                    text: String(repeating: "a", count: InputLimits.maximumTextBytes + 1)
                ))
            )
        }
    }

    @Test("The fill summary counts UTF-8 bytes")
    func summary() throws {
        let action = InputAction.element(.fill(
            application: .foreground,
            query: try ElementQuery(value: "Cidade"),
            text: "São"
        ))
        #expect(action.summary.textUTF8ByteCount == 4)
        #expect(action.summary.query == (try ElementQuery(value: "Cidade")))
    }
}

@Suite("Fill field relocation")
struct FillLocateTests {
    @Test("An old value may move to another field while the identified editor moves on screen")
    func moved() throws {
        let before = try Self.snapshot([("A", "old"), ("B", "other")])
        let resolved = try ElementQueryResolver.resolveEditor(ElementQuery(value: "old"), in: before)
        let field = try #require(DirectedTextField(target: resolved.nativeTarget, in: before))
        let after = try Self.snapshot([("B", "old"), ("A", "12-34")])
        let match = try #require(field.locate(in: after))
        #expect(match.accessibilityIdentifier == "A")
        #expect(TypedFieldReading(element: match) == TypedFieldReading(value: "12-34", secure: false))
    }

    @Test("An editor cannot be relocated across a change in identity, scope or completeness")
    func changed() throws {
        let before = try Self.snapshot([("A", "old")])
        let target = try ElementTarget(accessibilityIdentifier: "A", role: .textField)
        let field = try #require(DirectedTextField(target: target, in: before))
        for snapshot in try [
            Self.snapshot([("B", "new")]),
            Self.snapshot([("B", "new")], role: .searchField),
            Self.snapshot([("A", "new"), ("A", "new")]),
            Self.snapshot([(nil, "new")]),
            Self.snapshot([("A", "new")], role: .secureTextField),
            Self.snapshot([("A", "new")], generation: 2),
            Self.snapshot([("A", "new")], app: "com.example.other"),
            Self.snapshot([("A", "new")], truncated: true),
            Self.snapshot([("A", "new")], container: .other),
            Self.snapshot([("A", "new")], container: .listItem),
        ] {
            #expect(field.locate(in: snapshot) == nil)
        }
    }

    @Test("Neither an anonymous editor nor a recycled row key proves a destination")
    func unbound() throws {
        for snapshot in try [
            Self.snapshot([(nil, "old")]),
            Self.snapshot([("A", "old")], container: .listItem),
            Self.snapshot([("A", "old")], container: .list),
            Self.snapshot([("A", "old"), ("A", "other")], container: .listItem),
            Self.snapshot([("A", "other"), ("A", "old")], container: .listItem),
        ] {
            do {
                _ = try ElementQueryResolver.resolveEditor(ElementQuery(value: "old"), in: snapshot)
                Issue.record("The field had no unique identity outside a recyclable row.")
            } catch let error as TrailError {
                #expect(error.code == .targetNotActionable)
            }
        }
    }

    @Test("A tolerant text match cannot select an editor for a write")
    func tolerantMatch() throws {
        let query = try ElementQuery(value: "OLD")
        let screen = try Self.snapshot([("A", "old")])
        #expect(try ElementQueryResolver.resolve(query, in: screen).matchedBy == .tolerant)
        #expect(throws: TrailError.self) { try ElementQueryResolver.resolveEditor(query, in: screen) }
    }

    @Test("A named wrapper can direct text only to a single descendant editor")
    func wrapper() throws {
        let query = try ElementQuery(accessibilityIdentifier: "container")
        let snapshot = try Self.snapshot([("A", "old")], container: .other)
        let editor = try ElementQueryResolver.resolveEditor(query, in: snapshot)
        #expect(editor.nativeTarget.accessibilityIdentifier == "A")
        let ambiguous = try Self.snapshot([("A", "old"), ("B", "other")], container: .other)
        #expect(throws: TrailError.self) { try ElementQueryResolver.resolveEditor(query, in: ambiguous) }
    }

    private static func snapshot(
        _ fields: [(String?, String)], role: PerceptionRole = .textField, generation: UInt64 = 1,
        app: String = "com.example.app", truncated: Bool = false, container: PerceptionRole? = nil
    ) throws -> PerceptionSnapshot {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400), scale: 2)
        var nodes = [PlatformPerceptionNode(
            index: 0, parentIndex: nil, role: .application, platformRole: "Application",
            frameInScreenPoints: geometry.viewportInScreenPoints, enabled: true)]
        if let container {
            nodes.append(PlatformPerceptionNode(
                index: 1, parentIndex: 0, role: container, platformRole: "Group",
                accessibilityIdentifier: "container", frameInScreenPoints: geometry.viewportInScreenPoints, enabled: true))
        }
        for (offset, field) in fields.enumerated() {
            nodes.append(PlatformPerceptionNode(
                index: nodes.count, parentIndex: container == nil ? 0 : 1, role: role, platformRole: "TextField",
                accessibilityIdentifier: field.0, value: field.1,
                frameInScreenPoints: try ScreenRect(x: 10, y: 20 + Double(offset) * 80, width: 80, height: 44),
                enabled: true))
        }
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: app, geometry: geometry, nodes: nodes, truncated: truncated,
                truncationReason: truncated ? "node_limit" : nil),
            request: PerceptionRequest(applicationID: app), snapshotID: "snapshot-1",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "fill"),
            sessionID: "session-1", generation: generation, mutationSequence: 1, capturedAtMonotonicNanoseconds: 1)
    }
}

@Suite("Text field echo after type and fill", .timeLimit(.minutes(1)))
struct TextFieldEchoTests {
    @Test("A type never echoes a replacement at the same point")
    func replacedType() async throws {
        let fixture = try Self.makeFixture(fieldValue: "old")
        await fixture.adapter.setPerceptionSequence(
            [try Self.fieldObservation(value: "old"), try Self.fieldObservation(value: "other", id: "replacement")],
            applicationID: "app.vivaz.sample")
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID, owner: Self.owner("replacement-type")
        ) { access in
            try await access.performInput(Self.typeRequest(completion: Self.shortCompletion()))
        }
        #expect(receipt.typedField == nil)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A fill echoes the field as read, a clear included", arguments: [("GRU", "GRU"), ("", nil)])
    func fillEchoesField(text: String, fieldValue: String?) async throws {
        let fixture = try Self.makeFixture(fieldValue: fieldValue)
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("fill-echo")
        ) { access in
            try await access.performInput(try Self.request(text: text, completion: Self.shortCompletion()))
        }
        #expect(receipt.kind == .fill)
        #expect(receipt.typedField == TypedFieldReading(value: fieldValue ?? "", secure: false))
        #expect(await Self.inputEvents(fixture) == ["element:fill"])
        _ = await fixture.runtime.shutdown()
    }

    /// A mask may format the text, so a different value is reported, never judged: no error, no
    /// second fill.
    @Test("A fill reports a value other than the text without failing or filling again",
          arguments: ["123.456.789-09", "Florianopolis - FLGRU"])
    func fillNeverJudges(_ observed: String) async throws {
        let fixture = try Self.makeFixture(fieldValue: observed)
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("fill-no-verdict")
        ) { access in
            try await access.performInput(try Self.request(text: "12345678909", completion: Self.shortCompletion()))
        }
        #expect(receipt.typedField == TypedFieldReading(value: observed, secure: false))
        #expect(await Self.inputEvents(fixture) == ["element:fill"])
        _ = await fixture.runtime.shutdown()
    }

    @Test("A fill into a secure field never echoes its content")
    func fillSecureFieldWithheld() async throws {
        let fixture = try Self.makeFixture(fieldValue: "•••", role: .secureTextField)
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("fill-secure")
        ) { access in
            try await access.performInput(try Self.request(text: "secret", completion: Self.shortCompletion()))
        }
        #expect(receipt.typedField == TypedFieldReading(value: nil, secure: true))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A type echoes the field from the completion's read, without another read (D3)")
    func typeEchoesField() async throws {
        let fixture = try Self.makeFixture(fieldValue: "GRU")
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("type-echo")
        ) { access in
            try await access.performInput(try Self.typeRequest(completion: Self.shortCompletion()))
        }
        #expect(receipt.kind == .type)
        #expect(receipt.typedField == TypedFieldReading(value: "GRU", secure: false))
        #expect(await Self.inputEvents(fixture) == ["element:type"])
        _ = await fixture.runtime.shutdown()
    }

    @Test("A type into a secure field never echoes its content (D3)")
    func typeSecureFieldWithheld() async throws {
        let fixture = try Self.makeFixture(fieldValue: "•••", role: .secureTextField)
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("type-secure")
        ) { access in
            try await access.performInput(try Self.typeRequest(completion: Self.shortCompletion()))
        }
        let echo = try #require(receipt.typedField)
        #expect(echo.secure)
        #expect(echo.value == nil)
        _ = await fixture.runtime.shutdown()
    }

    /// The action never reads the field on its own: with nothing read after the keys there is no
    /// echo, so a dispatch costs no read and judges nothing.
    @Test("A dispatch-only type or fill has no read to echo", arguments: [true, false])
    func dispatchHasNoEcho(fill: Bool) async throws {
        let fixture = try Self.makeFixture(fieldValue: "GRU")
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("dispatch-no-echo")
        ) { access in
            try await access.performInput(fill
                ? try Self.request(text: "GRU", completion: .dispatch)
                : try Self.typeRequest(completion: .dispatch))
        }
        #expect(receipt.typedField == nil)
        _ = await fixture.runtime.shutdown()
    }

    @Test("The echo reports a showing placeholder as empty and cuts a long value")
    func typedReadingShape() throws {
        let placeholderShown = TypedFieldReading(element: try Self.element(value: "Search", placeholder: "Search"))
        #expect(placeholderShown.value == "")
        let long = String(repeating: "x", count: TypedFieldReading.maximumCharacters + 10)
        let cut = TypedFieldReading(element: try Self.element(value: long, placeholder: nil))
        #expect(cut.clipped)
        #expect(cut.value?.count == TypedFieldReading.maximumCharacters)
        #expect(cut.value?.last == "…")
    }

    private static func element(value: String?, placeholder: String?) throws -> PerceptionElement {
        PerceptionElement(
            elementID: "node-1",
            stableID: "stable-1",
            parentElementID: nil,
            index: 1,
            depth: 0,
            role: .textField,
            platformRole: "TextField",
            accessibilityIdentifier: "field",
            label: nil,
            title: nil,
            value: value,
            placeholder: placeholder,
            frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
            enabled: true,
            focused: nil,
            selected: nil
        )
    }

    /// The fake screen never changes, so the completion times out after reading it at least once.
    private static func shortCompletion() throws -> InputCompletionPolicy {
        try InputCompletionPolicy(
            mode: .change,
            timeoutMilliseconds: 300,
            pollIntervalMilliseconds: 50,
            quietWindowMilliseconds: 50
        )
    }

    private static func typeRequest(completion: InputCompletionPolicy) throws -> InputActionRequest {
        try InputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000010",
            action: .element(.type(
                application: try ApplicationTarget(identifier: "app.vivaz.sample"),
                query: try ElementQuery(accessibilityIdentifier: "field"),
                text: "GRU"
            )),
            completion: completion
        )
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator
    }

    private static func inputEvents(_ fixture: Fixture) async -> [String] {
        await fixture.adapter.recordedEvents().filter { $0.stage == .input }.map(\.detail)
    }

    private static func request(text: String, completion: InputCompletionPolicy) throws -> InputActionRequest {
        try InputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000009",
            action: .element(.fill(
                application: try ApplicationTarget(identifier: "app.vivaz.sample"),
                query: try ElementQuery(accessibilityIdentifier: "field"),
                text: text
            )),
            completion: completion
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "fill-\(suffix)",
            operation: "input.fill.test",
            correlationID: "correlation-\(suffix)"
        )
    }

    private static func fieldObservation(value: String?, id: String = "field") throws -> PlatformPerceptionObservation {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        return PlatformPerceptionObservation(
            applicationID: "app.vivaz.sample",
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0,
                    parentIndex: nil,
                    role: .application,
                    platformRole: "Application",
                    frameInScreenPoints: geometry.viewportInScreenPoints,
                    enabled: true
                ),
                PlatformPerceptionNode(
                    index: 1,
                    parentIndex: 0,
                    role: .textField,
                    platformRole: "TextField",
                    accessibilityIdentifier: id,
                    value: value,
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
                    enabled: true, focused: true
                ),
            ]
        )
    }

    private static func makeFixture(
        fieldValue: String?,
        role: PerceptionRole = .textField,
        input: FakeInputFixture? = nil
    ) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "fill-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Fill Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-fill",
            observedMonotonicNanoseconds: 1
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        let frame = try ScreenRect(x: 10, y: 20, width: 80, height: 44)
        let applicationID = "app.vivaz.sample"
        let perception = PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0,
                    parentIndex: nil,
                    role: .application,
                    platformRole: "Application",
                    frameInScreenPoints: geometry.viewportInScreenPoints,
                    enabled: true
                ),
                PlatformPerceptionNode(
                    index: 1,
                    parentIndex: 0,
                    role: role,
                    platformRole: "TextField",
                    accessibilityIdentifier: "field",
                    value: fieldValue,
                    frameInScreenPoints: frame,
                    enabled: true, focused: true
                ),
            ]
        )
        let outputFixture = try FakeOutputFixture(
            screen: geometry,
            screenshot: PlatformScreenshot(
                png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]
                    + Array("IHDR".utf8) + [0, 0, 0, 200, 0, 0, 1, 144]),
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            ),
            perceptionByApplicationID: [applicationID: perception]
        )
        var inputFixture = try input ?? FakeInputFixture(result: PlatformActionResult(
            resolution: InputResolution(
                method: .nativeElement, target: ElementTarget(accessibilityIdentifier: "field", role: role),
                frameInScreenPoints: frame),
            resolutionNanoseconds: 10,
            dispatchNanoseconds: 20
        ))
        inputFixture.elementGrounding = .runtime
        let adapter = FakeSessionAdapter(
            devices: [device],
            outputFixture: outputFixture,
            inputFixture: inputFixture
        )
        return Fixture(
            device: device,
            adapter: adapter,
            runtime: try RuntimeCoordinator(
                daemonBootID: "daemon-fill",
                adapters: [adapter],
                // The settle and completion windows run in virtual time (no wall-clock waits).
                clock: ShortSleepRuntimeClock(),
                idGenerator: FakeIDGenerator()
            )
        )
    }
}
