import Foundation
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
    @Test("The text field covering the resolved frame answers when the query named the old text")
    func frameFallback() throws {
        let snapshot = try Self.snapshot(value: "GRU")
        let query = try ElementQuery(value: "Florianopolis - FLN")
        let target = try ElementTarget(text: "Florianopolis - FLN", role: .textField)
        let found = FillVerifier.locate(
            query: query,
            target: target,
            frame: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
            in: snapshot
        )
        #expect(found?.value == "GRU")
        #expect(FillVerifier.locate(query: query, target: target, frame: nil, in: snapshot) == nil)
        #expect(FillVerifier.locate(
            query: query,
            target: target,
            frame: try ScreenRect(x: 0, y: 150, width: 10, height: 10),
            in: snapshot
        ) == nil)
    }

    private static func snapshot(value: String) throws -> PerceptionSnapshot {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        let observation = PlatformPerceptionObservation(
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
                    value: value,
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
                    enabled: true
                ),
            ]
        )
        return try PerceptionSnapshotBuilder.build(
            observation: observation,
            request: PerceptionRequest(applicationID: "app.vivaz.sample"),
            snapshotID: "snapshot-1",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "fill"),
            sessionID: "session-1",
            generation: 1,
            mutationSequence: 1,
            capturedAtMonotonicNanoseconds: 1
        )
    }
}

@Suite("Runtime fill action", .timeLimit(.minutes(1)))
struct RuntimeFillActionTests {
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

    @Test("A field that settles wrong (late app re-render) is filled again and then matches")
    func refillAfterSettledMismatch() async throws {
        let fixture = try Self.makeFixture(fieldValue: "GRU")
        let wrong = try Self.fieldObservation(value: "RU")
        let right = try Self.fieldObservation(value: "GRU")
        // Wrong for longer than one settle window, then right for good (the last one repeats).
        await fixture.adapter.setPerceptionSequence(
            Array(repeating: wrong, count: 6) + [right],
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
            attempts: 2
        ))
        #expect(await Self.inputEvents(fixture) == ["element:fill", "element:fill"])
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

    private static func fieldObservation(value: String?) throws -> PlatformPerceptionObservation {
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
                    accessibilityIdentifier: "field",
                    value: value,
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44),
                    enabled: true
                ),
            ]
        )
    }

    private static func makeFixture(
        fieldValue: String?,
        role: PerceptionRole = .textField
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
                    enabled: true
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
        let inputFixture = FakeInputFixture(result: PlatformActionResult(
            resolution: InputResolution(method: .nativeElement, frameInScreenPoints: frame),
            resolutionNanoseconds: 10,
            dispatchNanoseconds: 20
        ))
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
