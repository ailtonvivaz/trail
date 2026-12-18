import Foundation
import Testing
@testable import TrailClient

/// The brief response types of the brief agent surface: each is built from the full type,
/// encodes exactly the brief JSON, and leaves a key at its default value out.
@Suite("Brief response models")
struct BriefModelsTests {
    // MARK: Fixtures

    private static let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "brief-test")
    private static let geometry = ScreenGeometry(
        viewportInScreenPoints: .init(x: 0, y: 0, width: 402, height: 874),
        pixelSize: .init(width: 1206, height: 2622),
        scale: 3,
        orientation: .portrait
    )

    private static func element(
        _ index: Int, role: PerceptionRole, label: String, heading: Bool? = nil
    ) -> PerceptionElement {
        PerceptionElement(
            elementID: "node-\(index)",
            stableID: "stable-\(index)",
            index: index,
            depth: 0,
            role: role,
            platformRole: "XCUIElementTypeOther",
            label: label,
            frameInScreenPoints: .init(x: 0, y: Double(index) * 40, width: 300, height: 40),
            enabled: true,
            heading: heading
        )
    }

    private static func snapshot(
        presence: ApplicationPresence? = nil,
        screenReader: ScreenReaderState? = nil,
        keyboardVisible: Bool? = nil,
        readiness: PerceptionReadiness? = .ready,
        truncated: Bool = false,
        omitted: Int = 0
    ) -> PerceptionSnapshot {
        PerceptionSnapshot(
            snapshotID: "snapshot-1",
            projection: .agent,
            deviceID: "ios-simulator:1",
            applicationID: "com.apple.Preferences",
            geometry: geometry,
            quality: .complete,
            truncated: truncated,
            truncationReason: truncated ? "element_budget" : nil,
            omittedElementCount: omitted,
            keyboardVisible: keyboardVisible,
            readiness: readiness,
            elements: [
                element(0, role: .text, label: "Settings", heading: true),
                element(1, role: .button, label: "General"),
            ],
            presence: presence,
            screenReader: screenReader,
            sessionID: "session-1",
            generation: 1,
            mutationSequence: 2,
            capturedAtMonotonicNanoseconds: 3,
            semanticFingerprint: String(repeating: "a", count: 64),
            metadata: metadata
        )
    }

    private static let lines = ["e0 text \"Settings\" [heading]", "e1 button \"General\""]

    private static func synchronization(
        mode: SynchronizationMode = .change,
        terminal: SynchronizationTerminal = .changed,
        changed: Bool = true,
        snapshot: PerceptionSnapshot? = snapshot(),
        failureCode: TrailClientErrorCode? = nil,
        element: ElementWaitOutcome? = nil
    ) -> SynchronizationResult {
        SynchronizationResult(
            mode: mode,
            terminal: terminal,
            changed: changed,
            observationCount: 3,
            baseline: Self.snapshot().reference,
            terminalSnapshot: snapshot,
            timing: SynchronizationTiming(
                firstChangeNanoseconds: 1, settleNanoseconds: 2, totalNanoseconds: 3
            ),
            failureCode: failureCode,
            element: element
        )
    }

    private static func receipt(
        synchronization: SynchronizationResult? = nil,
        matchedBy: ElementMatchKind? = .exact,
        field: TypedFieldReading? = nil,
        scroll: ScrollOutcome? = nil
    ) -> ActionReceipt {
        ActionReceipt(
            actionID: "action-1",
            deviceID: "ios-simulator:1",
            sessionID: "session-1",
            generation: 1,
            sequence: 4,
            kind: .tap,
            scope: .element,
            outcome: .performed,
            action: .init(kind: .tap, scope: .element),
            resolution: InputResolution(method: .nativeElement, matchedBy: matchedBy),
            timing: ActionTiming(
                queueNanoseconds: 1, resolutionNanoseconds: 1, dispatchNanoseconds: 1, totalNanoseconds: 3
            ),
            synchronization: synchronization,
            typedField: field,
            scroll: scroll,
            metadata: metadata
        )
    }

    private static func descriptor(
        reference: String = "6c72e7cf",
        state: DeviceObservedState = .stopped,
        screenReader: ScreenReaderState? = nil,
        connection: PhysicalDeviceConnection? = nil,
        holder: TrailDeviceHolder? = nil,
        usage: DeviceUsage? = .free,
        name: String = "Trail Token Diet",
        modelName: String? = nil
    ) -> DeviceDescriptor {
        DeviceDescriptor(
            deviceID: "ios-simulator:\(reference)-0000-0000-0000-000000000000",
            reference: reference,
            platform: .ios,
            environment: connection == nil ? .simulator : .physical,
            name: name,
            runtime: "iOS 27.2",
            modelName: modelName,
            observedState: state,
            bootIdentity: "boot-secret",
            sessionReadiness: .notProbed,
            diagnostic: nil,
            screenReader: screenReader,
            physicalConnection: connection,
            observedMonotonicNanoseconds: 9,
            holder: holder,
            usage: usage
        )
    }

    /// The encoded value must equal the JSON literal exactly: same keys (none extra), same values.
    private func expectJSON<T: Encodable>(
        _ value: T, _ expected: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let data = try JSONEncoder().encode(value)
        let actual = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let wanted = try JSONSerialization.jsonObject(
            with: Data(expected.utf8), options: [.fragmentsAllowed]
        )
        #expect(
            (actual as AnyObject).isEqual(wanted),
            "got \(String(data: data, encoding: .utf8) ?? "")",
            sourceLocation: sourceLocation
        )
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        #expect(try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) == value)
    }

    // MARK: ScreenBrief

    @Test("a default screen is the app and its lines")
    func screenDefault() throws {
        let brief = ScreenBrief(Self.snapshot(presence: .foreground, readiness: .ready))
        try expectJSON(brief, """
        {"app":"com.apple.Preferences","lines":["e0 text \\"Settings\\" [heading]","e1 button \\"General\\""]}
        """)
        #expect(brief.lines == Self.lines)
        try roundTrip(brief)
    }

    @Test("only what departs from the default is encoded")
    func screenNonDefault() throws {
        let brief = ScreenBrief(Self.snapshot(
            presence: .visible,
            screenReader: ScreenReaderState(enabled: true, reader: .voiceOver),
            keyboardVisible: true,
            readiness: .loading,
            truncated: true,
            omitted: 4
        ))
        try expectJSON(brief, """
        {"app":"com.apple.Preferences","presence":"visible","screenReader":"voiceOver","keyboard":true,
         "readiness":"loading","truncated":true,"omitted":4,
         "lines":["e0 text \\"Settings\\" [heading]","e1 button \\"General\\""]}
        """)
        try roundTrip(brief)
    }

    @Test("a reader that is off and a keyboard that is down leave no key")
    func screenReaderOff() throws {
        let brief = ScreenBrief(Self.snapshot(
            screenReader: ScreenReaderState(enabled: false, reader: .talkBack), keyboardVisible: false
        ))
        #expect(brief.screenReader == nil)
        #expect(brief.keyboard == false)
        let object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(brief)) as? [String: Any]
        )
        #expect(Set(object.keys) == ["app", "lines"])
    }

    @Test("format full gives elements in place of lines")
    func screenFull() throws {
        let snapshot = Self.snapshot()
        let brief = ScreenBrief(snapshot, format: .full)
        #expect(brief.lines == nil)
        #expect(brief.elements == snapshot.elements)
        let object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(brief)) as? [String: Any]
        )
        #expect(Set(object.keys) == ["app", "elements"])
        try roundTrip(brief)
    }

    // MARK: ActionBrief

    @Test("an action with a wait is the verdict and the screen")
    func actionWithWait() throws {
        let brief = ActionBrief(Self.receipt(synchronization: Self.synchronization()))
        try expectJSON(brief, """
        {"outcome":"performed","changed":true,"terminal":"changed",
         "screen":{"app":"com.apple.Preferences",
                   "lines":["e0 text \\"Settings\\" [heading]","e1 button \\"General\\""]}}
        """)
        try roundTrip(brief)
    }

    @Test("an action without a wait is only the verdict")
    func actionDispatch() throws {
        try expectJSON(ActionBrief(Self.receipt()), #"{"outcome":"performed"}"#)
        // A `dispatch` synchronization carries no verdict of a wait either.
        let dispatch = Self.synchronization(mode: .dispatch, snapshot: nil)
        try expectJSON(ActionBrief(Self.receipt(synchronization: dispatch)), #"{"outcome":"performed"}"#)
    }

    @Test("an action whose wait failed names the failure and does not claim whether the screen changed")
    func actionWaitFailed() throws {
        let failed = Self.synchronization(
            terminal: .failed, changed: false, snapshot: nil, failureCode: .sessionStale
        )
        let brief = ActionBrief(Self.receipt(synchronization: failed))
        #expect(brief.terminal == .failed)
        #expect(brief.failureCode == .sessionStale)
        #expect(brief.changed == nil)
    }

    @Test("matchedBy, field, scrolled and element state appear only when they exist")
    func actionExtras() throws {
        let element = ElementWaitOutcome(
            until: .actionable, satisfied: true, state: .actionable, matchedBy: .tolerant, candidateCount: 1
        )
        let brief = ActionBrief(Self.receipt(
            synchronization: Self.synchronization(
                terminal: .satisfied, changed: false, snapshot: nil, element: element
            ),
            matchedBy: .tolerant,
            field: TypedFieldReading(value: "123.456.789-09", secure: false),
            scroll: ScrollOutcome(swipes: 2, direction: .down, containerID: "node-7", reachedEnd: true)
        ))
        try expectJSON(brief, """
        {"outcome":"performed","changed":false,"terminal":"satisfied","matchedBy":"tolerant",
         "field":{"value":"123.456.789-09"},
         "scrolled":{"swipes":2,"direction":"down","reachedEnd":true},
         "element":{"state":"actionable"}}
        """)
        try roundTrip(brief)

        let secure = ActionBrief(Self.receipt(field: TypedFieldReading(value: nil, secure: true)))
        try expectJSON(secure, #"{"outcome":"performed","field":{"secure":true}}"#)
        let clipped = ActionBrief(Self.receipt(field: TypedFieldReading(value: "ab…", secure: false, clipped: true)))
        try expectJSON(clipped, #"{"outcome":"performed","field":{"value":"ab…","clipped":true}}"#)
    }

    // MARK: SynchronizationBrief

    @Test("a wait is the terminal, whether it changed and the screen")
    func synchronization() throws {
        let brief = SynchronizationBrief(
            Self.synchronization(terminal: .settled, changed: false)
        )
        try expectJSON(brief, """
        {"terminal":"settled","changed":false,
         "screen":{"app":"com.apple.Preferences",
                   "lines":["e0 text \\"Settings\\" [heading]","e1 button \\"General\\""]}}
        """)
        try roundTrip(brief)
        let wait = SynchronizationWaitResult(
            synchronization: Self.synchronization(terminal: .settled, changed: false), metadata: Self.metadata
        )
        #expect(SynchronizationBrief(wait) == brief)
    }

    @Test("a timed out element wait carries failureCode and element state")
    func synchronizationTimedOut() throws {
        let element = ElementWaitOutcome(until: .appears, satisfied: false, state: .notFound, candidateCount: 0)
        let brief = SynchronizationBrief(Self.synchronization(
            mode: .element, terminal: .timedOut, changed: false, snapshot: nil,
            failureCode: .timeout, element: element
        ))
        try expectJSON(brief, """
        {"terminal":"timedOut","changed":false,"failureCode":"timeout","element":{"state":"notFound"}}
        """)
        try roundTrip(brief)
    }

    // MARK: ScrollBrief

    @Test("a scroll is the movement and the screen, flat")
    func scroll() throws {
        let result = ScrollResult(
            deviceID: "ios-simulator:1",
            applicationID: "com.apple.Preferences",
            scroll: ScrollOutcome(swipes: 1, direction: .down, containerID: "node-4", reachedEnd: false),
            terminalSnapshot: Self.snapshot(),
            metadata: Self.metadata
        )
        let brief = ScrollBrief(result)
        try expectJSON(brief, """
        {"swipes":1,"direction":"down","reachedEnd":false,
         "screen":{"app":"com.apple.Preferences",
                   "lines":["e0 text \\"Settings\\" [heading]","e1 button \\"General\\""]}}
        """)
        #expect(brief.movement == ScrollMovement(swipes: 1, direction: .down, reachedEnd: false))
        try roundTrip(brief)
    }

    @Test("a scroll with a target adds its element state")
    func scrollWithTarget() throws {
        let result = ScrollResult(
            deviceID: "ios-simulator:1",
            applicationID: "com.apple.Preferences",
            scroll: ScrollOutcome(swipes: 3, direction: .up, reachedEnd: true),
            element: ElementWaitOutcome(until: .appears, satisfied: true, state: .present, candidateCount: 1),
            metadata: Self.metadata
        )
        try expectJSON(
            ScrollBrief(result),
            #"{"swipes":3,"direction":"up","reachedEnd":true,"element":{"state":"present"}}"#
        )
    }

    // MARK: DeviceListBrief

    @Test("a device is a reference, a name, platform, environment, state and use")
    func device() throws {
        let list = DeviceList(devices: [Self.descriptor()], diagnostics: [], metadata: Self.metadata)
        let brief = DeviceListBrief(list)
        try expectJSON(brief, """
        {"devices":[{"ref":"6c72e7cf","name":"Trail Token Diet","platform":"ios",
                     "environment":"simulator","state":"off","use":"free"}]}
        """)
        try roundTrip(brief)
    }

    @Test("model follows the name unless it is the name")
    func deviceModel() throws {
        let named = Self.descriptor(modelName: "iPhone 17 Pro")
        let sameAsName = Self.descriptor(reference: "abcd1234", name: "Pixel 8", modelName: "Pixel 8")
        let brief = DeviceListBrief(
            DeviceList(devices: [named, sameAsName], diagnostics: [], metadata: Self.metadata)
        )
        #expect(brief.devices.map(\.model) == ["iPhone 17 Pro", nil])
        try roundTrip(brief)
    }

    @Test("use tells this Trail from another, and lock, transport and reader show only when present")
    func deviceExtras() throws {
        let mine = Self.descriptor(
            state: .started,
            screenReader: ScreenReaderState(enabled: true, reader: .voiceOver),
            usage: DeviceUsage(state: .inUse, requested: true)
        )
        let theirs = Self.descriptor(
            reference: "abcd1234",
            state: .started,
            holder: TrailDeviceHolder(
                processID: 1, dataHome: "/private/home", executable: "/bin/traild",
                buildIdentity: nil, sinceMilliseconds: 5
            )
        )
        let physical = Self.descriptor(
            reference: "feed0001",
            state: .started,
            connection: PhysicalDeviceConnection(
                transports: [.network], activeTransport: .network, hardwareModel: "iPhone17,1"
            )
        )
        let list = DeviceList(devices: [mine, theirs, physical], diagnostics: [], metadata: Self.metadata)
        let brief = DeviceListBrief(list, locks: [physical.deviceID: .locked])
        try expectJSON(brief, """
        {"devices":[
          {"ref":"6c72e7cf","name":"Trail Token Diet","platform":"ios","environment":"simulator",
           "state":"on","use":"thisTrail","screenReader":"voiceOver"},
          {"ref":"abcd1234","name":"Trail Token Diet","platform":"ios","environment":"simulator",
           "state":"on","use":"otherTrail"},
          {"ref":"feed0001","name":"Trail Token Diet","platform":"ios","environment":"physical",
           "state":"on","use":"free","lock":"locked","transport":"wifi"}]}
        """)
        try roundTrip(brief)
    }

    @Test("an unlocked device has no lock key; diagnostics and setup show only when not empty")
    func deviceListExtras() throws {
        let setup = HostPlatformSetup(adapterID: "android", platform: .android, reason: .androidSDKNotFound)
        let diagnostic = SafeDiagnostic(code: "adb_missing", message: "adb is not installed.")
        let list = DeviceList(
            devices: [Self.descriptor()],
            diagnostics: [diagnostic],
            notConfigured: [setup],
            configurationRequired: true,
            metadata: Self.metadata
        )
        let brief = DeviceListBrief(list, locks: [Self.descriptor().deviceID: .unlocked])
        try expectJSON(brief, """
        {"devices":[{"ref":"6c72e7cf","name":"Trail Token Diet","platform":"ios",
                     "environment":"simulator","state":"off","use":"free"}],
         "notConfigured":[{"adapterId":"android","platform":"android","reason":"android_sdk_not_found"}],
         "diagnostics":[{"code":"adb_missing","message":"adb is not installed.","fields":[]}]}
        """)
        try roundTrip(brief)
    }

    @Test("a power result is the device reference and its state")
    func power() throws {
        let started = DeviceStartReceipt(
            device: Self.descriptor(state: .started), alreadyStarted: false, metadata: Self.metadata
        )
        try expectJSON(DevicePowerBrief(started), #"{"device":"6c72e7cf","state":"on"}"#)
        let stopped = DeviceStopReceipt(
            device: Self.descriptor(state: .stopped), alreadyStopped: false, metadata: Self.metadata
        )
        try expectJSON(DevicePowerBrief(stopped), #"{"device":"6c72e7cf","state":"off"}"#)
    }

    // MARK: ApplicationBrief

    @Test("an application operation is the operation, the app and completed")
    func applicationOperation() throws {
        let receipt = ApplicationOperationReceipt(
            operation: .launch,
            deviceID: "ios-simulator:1",
            applicationID: "com.x",
            selectedApplicationID: "com.x",
            sessionID: "session-1",
            generation: 1,
            sequence: 6,
            metadata: Self.metadata
        )
        let brief = ApplicationBrief(receipt)
        try expectJSON(brief, #"{"operation":"launch","app":"com.x","completed":true}"#)
        try roundTrip(brief)
        let url = ApplicationOperationReceipt(
            operation: .openURL, deviceID: "d", applicationID: nil, selectedApplicationID: nil,
            sessionID: "s", generation: 1, sequence: 1, metadata: Self.metadata
        )
        try expectJSON(ApplicationBrief(url), #"{"operation":"open_url","completed":true}"#)
    }

    @Test("the front application is the app and its surface; visible only on a split screen")
    func applicationFront() throws {
        func context(visible: [String]?) -> ApplicationContextSnapshot {
            ApplicationContextSnapshot(
                deviceID: "ios-simulator:1", sessionID: "s", sessionGeneration: 1,
                surface: .application, surfaceApplicationID: "com.x", visibleApplicationIDs: visible,
                selectedApplicationID: "com.x", applicationPresence: nil, observationGeneration: nil,
                observationSequence: nil, observedAtMonotonicNanoseconds: nil, health: .healthy,
                lastFailureCode: nil,
                metrics: ApplicationContextMetrics(
                    eventCount: 0, pullCount: 0, recoveryCount: 0, ignoredObservationCount: 0
                ),
                metadata: Self.metadata
            )
        }
        try expectJSON(
            ApplicationFrontBrief(context(visible: ["com.x"])), #"{"deviceId":"ios-simulator:1","selectedApplicationId":"com.x","app":"com.x","surface":"application"}"#
        )
        try expectJSON(
            ApplicationFrontBrief(context(visible: ["com.x", "com.y"])),
            #"{"deviceId":"ios-simulator:1","selectedApplicationId":"com.x","app":"com.x","surface":"application","visible":["com.x","com.y"]}"#
        )
    }

    @Test("the application list and info drop metadata, and empty lists")
    func applicationListAndInfo() throws {
        let app = InstalledApplication(applicationID: "com.x", name: "X", isSystem: false, version: "1.0")
        let list = ApplicationListBrief(
            ApplicationList(applications: [app], selectedApplicationID: "com.x", metadata: Self.metadata)
        )
        try expectJSON(list, """
        {"applications":[{"applicationID":"com.x","name":"X","isSystem":false,"version":"1.0"}],
         "selectedApplicationId":"com.x"}
        """)
        let info = ApplicationInfoBrief(ApplicationDetails(
            application: app, installedAt: nil, updatedAt: nil, minimumOSVersion: "17.0",
            buildType: .debug, urlSchemes: [], linkDomains: [], bundleSizeBytes: nil,
            dataSizeBytes: nil, dataContainerPath: nil, metadata: Self.metadata
        ))
        try expectJSON(info, """
        {"application":{"applicationID":"com.x","name":"X","isSystem":false,"version":"1.0"},
         "minimumOSVersion":"17.0","buildType":"debug"}
        """)
    }

    // MARK: ScreenInfoBrief

    @Test("screen info is the viewport, the scale and the orientation")
    func screenInfo() throws {
        let info = ScreenInfo(
            deviceID: "ios-simulator:1", geometry: Self.geometry, sessionID: "s", generation: 1,
            capturedAtMonotonicNanoseconds: 5, metadata: Self.metadata
        )
        let brief = ScreenInfoBrief(info)
        try expectJSON(brief, #"{"viewport":[402,874],"scale":3,"orientation":"portrait"}"#)
        try roundTrip(brief)
    }
}
