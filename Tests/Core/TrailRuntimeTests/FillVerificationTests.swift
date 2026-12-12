import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Fill verification classifier")
struct FillVerificationClassifierTests {
    private static func read(
        _ value: String?,
        placeholder: String? = nil,
        secure: Bool = false
    ) -> PlatformElementTextReading {
        PlatformElementTextReading(value: value, placeholder: placeholder, secure: secure)
    }

    @Test("An exact read is matched and echoes the value")
    func exact() {
        #expect(FillVerifier.classify(expected: "GRU", reading: Self.read("GRU"))
            == .verified(.init(outcome: .matched, observedValue: "GRU")))
    }

    @Test("A showing placeholder or no value is an empty field, so a clear matches")
    func placeholderIsEmpty() {
        #expect(FillVerifier.classify(expected: "", reading: Self.read("Search", placeholder: "Search"))
            == .verified(.init(outcome: .matched, observedValue: "")))
        #expect(FillVerifier.classify(expected: "", reading: Self.read(nil))
            == .verified(.init(outcome: .matched, observedValue: "")))
        #expect(FillVerifier.classify(expected: "", reading: Self.read(""))
            == .verified(.init(outcome: .matched, observedValue: "")))
    }

    @Test(
        "Masks that only format the same letters and digits are transformed",
        arguments: [
            ("12345678909", "123.456.789-09"),
            ("11987654321", "(11) 98765-4321"),
            ("05112026", "05/11/2026"),
            ("abc1d23", "ABC-1D23"),
        ]
    )
    func masks(expected: String, observed: String) {
        #expect(FillVerifier.classify(expected: expected, reading: Self.read(observed))
            == .verified(.init(outcome: .transformed, observedValue: observed)))
    }

    @Test("A leftover of the old value is a mismatch, the PR #8 bug")
    func leftover() {
        #expect(FillVerifier.classify(expected: "GRU", reading: Self.read("Florianopolis - FLGRU"))
            == .mismatch(observed: "Florianopolis - FLGRU"))
        // A doubled controlled value (rc.11) is not a mask.
        #expect(FillVerifier.classify(expected: "GRU", reading: Self.read("GRUGRU"))
            == .mismatch(observed: "GRUGRU"))
    }

    @Test("Wrong text and a clear that left text are mismatches")
    func wrong() {
        #expect(FillVerifier.classify(expected: "GRU", reading: Self.read("GIG"))
            == .mismatch(observed: "GIG"))
        #expect(FillVerifier.classify(expected: "", reading: Self.read("x"))
            == .mismatch(observed: "x"))
        // Punctuation is not significant, so "---" cannot be proven transformed.
        #expect(FillVerifier.classify(expected: "---", reading: Self.read("—"))
            == .mismatch(observed: "—"))
    }

    @Test("Secure and unreadable fields are unverifiable, never matched")
    func unverifiable() {
        #expect(FillVerifier.classify(expected: "secret", reading: Self.read("••••••", secure: true))
            == .verified(.init(outcome: .unverifiable, unverifiableReason: .secureField)))
        #expect(FillVerifier.classify(expected: "secret", reading: nil)
            == .verified(.init(outcome: .unverifiable, unverifiableReason: .unreadable)))
    }

    @Test("Text equal to the placeholder cannot be told from an empty field")
    func placeholderAmbiguity() {
        #expect(FillVerifier.classify(expected: "Search", reading: Self.read("Search", placeholder: "Search"))
            == .verified(.init(
                outcome: .unverifiable,
                unverifiableReason: .indistinguishableFromPlaceholder
            )))
    }

    @Test("An unverifiable verdict never carries a value")
    func unverifiableDropsValue() {
        let verification = FillVerification(outcome: .unverifiable, observedValue: "leak")
        #expect(verification.observedValue == nil)
        #expect(verification.unverifiableReason == .unreadable)
        #expect(FillVerification(outcome: .matched, unverifiableReason: .secureField).unverifiableReason == nil)
    }

    @Test("The failure names expected and observed, bounded")
    func failure() {
        let long = String(repeating: "a", count: 2000)
        let error = FillVerifier.failure(expected: "GRU", observed: long, actionID: "id", attempts: 2)
        #expect(error.code == .fillVerificationFailed)
        #expect(error.retryable == false)
        #expect(error.details.first { $0.key == "expectedText" }?.value == "GRU")
        let observed = error.details.first { $0.key == "observedText" }?.value ?? ""
        #expect(observed.count == FillVerifier.maximumDetailCharacters + 1)
        #expect(error.details.first { $0.key == "attempts" }?.value == "2")
        #expect(TrailErrorCode.fillVerificationFailed.rawValue == "fill_verification_failed")
    }
}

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
        #expect(FillVerifier.classify(expected: "1234", reading: FillVerifier.reading(of: match))
            == .verified(.init(outcome: .transformed, observedValue: "12-34")))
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

@Suite("Runtime fill action", .timeLimit(.minutes(1)))
struct RuntimeFillActionTests {
    enum Change: CaseIterable, Sendable {
        case otherFocus, missingFocus, ambiguousFocus, replacement, window, row
    }

    @Test("A settled mismatch cannot authorize a second edit after the receiver changes",
          arguments: Change.allCases)
    func refillRecipient(_ change: Change) async throws {
        let before = try Self.editors()
        let after = try Self.editors(change)
        let effects = Mutex((buffers: ["old", "keep"], writes: [Int]()))
        let input = FakeInputFixture { action in
            guard case let .element(.fill(_, target, text)) = action else {
                throw TrailError(code: .internal, message: "Expected a fill.")
            }
            // The provider resolves the exact identifier anew on every dispatch. The app
            // drops a character on the first edit, then changes after the last settled read.
            return try effects.withLock { state in
                let tree = state.writes.isEmpty ? before : after
                let fields = tree.nodes.filter { $0.role == .textField }
                guard let index = fields.firstIndex(where: {
                    $0.accessibilityIdentifier == target.accessibilityIdentifier
                }) else { throw TrailError(code: .targetNotFound, message: "Editor detached.") }
                state.buffers[index] = state.writes.isEmpty ? String(text.dropLast()) : text
                state.writes.append(index)
                return PlatformActionResult(
                    resolution: InputResolution(method: .nativeElement, target: target,
                                                frameInScreenPoints: fields[index].frameInScreenPoints),
                    resolutionNanoseconds: 10, dispatchNanoseconds: 20)
            }
        }
        let fixture = try Self.makeFixture(fieldValue: "old", input: input)
        // One grounding and five reads at 0, 150, 300, 450 and 600 ms.
        await fixture.adapter.setPerceptionSequence(
            [before] + Array(repeating: try Self.editors(value: "ne"), count: 5) + [after],
            applicationID: "app.vivaz.sample")
        do {
            let receipt = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID, owner: Self.owner("receiver")
            ) { try await $0.performInput(Self.request(text: "new")) }
            #expect(receipt.fillVerification == FillVerification(
                outcome: .unverifiable, unverifiableReason: .targetNotFound))
        } catch {
            Issue.record(error)
        }
        #expect(await Self.inputEvents(fixture) == ["element:fill"])
        #expect(effects.withLock { $0.writes } == [0])
        #expect(effects.withLock { $0.buffers } == ["ne", "keep"])
        _ = await fixture.runtime.shutdown()
    }

    private static func editors(_ change: Change? = nil, value: String = "old") throws -> PlatformPerceptionObservation {
        let geometry = try Self.fieldObservation(value: nil).geometry
        let screen = geometry.viewportInScreenPoints
        let reused = change == .window || change == .row
        let firstID = reused || change == .replacement ? "detached" : "field"
        let firstFocus: Bool? = change == .missingFocus ? nil : !reused && change != .otherFocus
        return PlatformPerceptionObservation(applicationID: "app.vivaz.sample", geometry: geometry, nodes: [
            PlatformPerceptionNode(index: 0, parentIndex: nil, role: .application, platformRole: "Application",
                                   frameInScreenPoints: screen, enabled: true),
            PlatformPerceptionNode(index: 1, parentIndex: 0, role: change == .row ? .listItem : .window,
                                   platformRole: "Container", accessibilityIdentifier: change == .window ? "sheet" : "main",
                                   frameInScreenPoints: screen, enabled: true),
            PlatformPerceptionNode(index: 2, parentIndex: 1, role: .textField, platformRole: "TextField",
                                   accessibilityIdentifier: firstID, value: change == nil ? value : "ne",
                                   frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
                                   enabled: true, focused: firstFocus),
            PlatformPerceptionNode(index: 3, parentIndex: 1, role: .textField, platformRole: "TextField",
                                   accessibilityIdentifier: reused ? "field" : "other", value: "keep",
                                   frameInScreenPoints: try ScreenRect(x: 10, y: 90, width: 80, height: 44),
                                   enabled: true, focused: reused || change == .otherFocus || change == .ambiguousFocus),
        ])
    }

    @Test("A replacement at the same point cannot confirm or trigger another fill", arguments: ["GRU", "other"])
    func replaced(_ value: String) async throws {
        let fixture = try Self.makeFixture(fieldValue: "old")
        await fixture.adapter.setPerceptionSequence(
            [try Self.fieldObservation(value: "old"), try Self.fieldObservation(value: value, id: "replacement")],
            applicationID: "app.vivaz.sample")
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID, owner: Self.owner("replacement")
        ) { access in
            try await access.performInput(Self.request(text: "GRU"))
        }
        #expect(receipt.fillVerification == FillVerification(outcome: .unverifiable, unverifiableReason: .targetNotFound))
        #expect(await Self.inputEvents(fixture) == ["element:fill"])
        _ = await fixture.runtime.shutdown()
    }

    @Test("A mask or mismatch that changes fields during verification cannot trigger a retry",
          arguments: ["12-34", "12"])
    func replacedDuringReadBack(_ observed: String) async throws {
        let fixture = try Self.makeFixture(fieldValue: "old")
        await fixture.adapter.setPerceptionSequence(
            [try Self.fieldObservation(value: "old"), try Self.fieldObservation(value: observed),
             try Self.fieldObservation(value: "1234", id: "replacement")],
            applicationID: "app.vivaz.sample")
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID, owner: Self.owner("changed-during-read")
        ) { access in
            try await access.performInput(Self.request(text: "1234"))
        }
        #expect(receipt.fillVerification == FillVerification(outcome: .unverifiable, unverifiableReason: .targetNotFound))
        #expect(await Self.inputEvents(fixture) == ["element:fill"])
        _ = await fixture.runtime.shutdown()
    }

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

    @Test("A fill whose field reads the text back returns a matched receipt")
    func matched() async throws {
        let fixture = try Self.makeFixture(fieldValue: "GRU")
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("matched")
        ) { access in
            try await access.performInput(try Self.request(text: "GRU"))
        }
        #expect(receipt.kind == .fill)
        #expect(receipt.fillVerification == FillVerification(outcome: .matched, observedValue: "GRU"))
        #expect(await Self.inputEvents(fixture) == ["element:fill"])
        _ = await fixture.runtime.shutdown()
    }

    @Test("A clear of an empty field matches")
    func clear() async throws {
        let fixture = try Self.makeFixture(fieldValue: nil)
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("clear")
        ) { access in
            try await access.performInput(try Self.request(text: ""))
        }
        #expect(receipt.fillVerification == FillVerification(outcome: .matched, observedValue: ""))
        _ = await fixture.runtime.shutdown()
    }

    @Test("A leftover that stays fails typed after one re-fill, and keeps the generation")
    func mismatch() async throws {
        let fixture = try Self.makeFixture(fieldValue: "Florianopolis - FLGRU")
        do {
            _ = try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("mismatch")
            ) { access in
                try await access.performInput(try Self.request(text: "GRU"))
            }
            Issue.record("The fill should have failed verification.")
        } catch let error as TrailError {
            #expect(error.code == .fillVerificationFailed)
            #expect(error.details.contains(.init(key: "expectedText", value: "GRU")))
            #expect(error.details.contains(.init(key: "observedText", value: "Florianopolis - FLGRU")))
            #expect(error.details.contains(.init(key: "attempts", value: "2")))
        }
        // The settled mismatch is filled once more, never a third time.
        #expect(await Self.inputEvents(fixture) == ["element:fill", "element:fill"])
        let healthy = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("after")
        ) { try await $0.ping() }
        #expect(healthy.generation == 1)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A settled mismatch only needs a second edit if the focused field still holds it",
          arguments: [true, false])
    func refillAfterSettledMismatch(correctedBeforeDispatch: Bool) async throws {
        let fixture = try Self.makeFixture(fieldValue: "GRU")
        let wrong = try Self.fieldObservation(value: "RU")
        let right = try Self.fieldObservation(value: "GRU")
        // The app corrects the value either just before dispatch or after the second edit.
        await fixture.adapter.setPerceptionSequence(
            Array(repeating: wrong, count: correctedBeforeDispatch ? 6 : 7) + [right],
            applicationID: "app.vivaz.sample"
        )
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("refill")
        ) { access in
            try await access.performInput(try Self.request(text: "GRU"))
        }
        #expect(receipt.fillVerification == FillVerification(
            outcome: .matched,
            observedValue: "GRU",
            attempts: correctedBeforeDispatch ? 1 : 2
        ))
        let expected = correctedBeforeDispatch ? ["element:fill"] : ["element:fill", "element:fill"]
        #expect(await Self.inputEvents(fixture) == expected)
        _ = await fixture.runtime.shutdown()
    }

    @Test("A mask still formatting is read until it stops, then reported transformed once")
    func maskSettlesBeforeTransformed() async throws {
        let fixture = try Self.makeFixture(fieldValue: "123.456.789-09")
        // The CPF mask lands the hyphen after the digits (a production iOS app).
        await fixture.adapter.setPerceptionSequence(
            [
                try Self.fieldObservation(value: "123.456.78909"),
                try Self.fieldObservation(value: "123.456.78909"),
                try Self.fieldObservation(value: "123.456.789-09"),
            ],
            applicationID: "app.vivaz.sample"
        )
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("mask-settle")
        ) { access in
            try await access.performInput(try Self.request(text: "12345678909"))
        }
        #expect(receipt.fillVerification == FillVerification(
            outcome: .transformed,
            observedValue: "123.456.789-09"
        ))
        #expect(await Self.inputEvents(fixture) == ["element:fill"])
        _ = await fixture.runtime.shutdown()
    }

    @Test("A secure field is unverifiable, never matched")
    func secure() async throws {
        let fixture = try Self.makeFixture(fieldValue: nil, role: .secureTextField)
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("secure")
        ) { access in
            try await access.performInput(try Self.request(text: "secret"))
        }
        #expect(receipt.fillVerification == FillVerification(
            outcome: .unverifiable,
            unverifiableReason: .secureField
        ))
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
        #expect(receipt.fillVerification == nil)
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

    @Test("A dispatch-only type has no read to echo (D3)")
    func typeDispatchHasNoEcho() async throws {
        let fixture = try Self.makeFixture(fieldValue: "GRU")
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("type-dispatch")
        ) { access in
            try await access.performInput(try Self.typeRequest(completion: .dispatch))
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

    private static func request(text: String) throws -> InputActionRequest {
        try InputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000009",
            action: .element(.fill(
                application: try ApplicationTarget(identifier: "app.vivaz.sample"),
                query: try ElementQuery(accessibilityIdentifier: "field"),
                text: text
            ))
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
