import TrailClient

/// Fixed synthetic receipts for the response budget: the same ids,
/// timestamps and geometry on every run, so a size only moves when the response format moves.
/// The screen is a Settings-like iOS list of 15 elements; the device list has 10 devices.
enum TrailMCPBudgetFixtures {
    static let deviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
    static let applicationID = "com.apple.Preferences"
    static let actionID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    static let sessionID = "session-budget"

    static func metadata(_ correlation: String = "budget-correlation") -> ResponseMetadata {
        ResponseMetadata(protocolVersion: .current, correlationID: correlation)
    }

    static let geometry = ScreenGeometry(
        viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
        pixelSize: .init(width: 1170, height: 2532),
        scale: 3,
        orientation: .portrait,
        devicePhysicalOrientation: .portrait
    )

    // MARK: Screen

    /// Settings-like screen: a heading, a search field, one switch and twelve cells, 15 in all.
    static func screenElements() -> [PerceptionElement] {
        let cells: [(label: String, value: String?)] = [
            ("Apple Account", nil),
            ("Wi-Fi", "Home"),
            ("Bluetooth", "On"),
            ("Cellular", nil),
            ("Personal Hotspot", "Off"),
            ("Notifications", nil),
            ("Sounds & Haptics", nil),
            ("Focus", nil),
            ("Screen Time", nil),
            ("General", nil),
            ("Control Center", nil),
            ("Display & Brightness", nil),
        ]
        var elements: [PerceptionElement] = [
            element(
                0, role: .text, platformRole: "XCUIElementTypeStaticText", label: "Settings",
                y: 60, height: 44, heading: true
            ),
            element(
                1, role: .searchField, platformRole: "XCUIElementTypeSearchField", label: "Search",
                placeholder: "Search", y: 112, height: 36
            ),
            element(
                2, role: .switch, platformRole: "XCUIElementTypeSwitch", label: "Airplane Mode",
                value: "0", y: 164, height: 44, checkable: true, checked: false
            ),
        ]
        for (offset, cell) in cells.enumerated() {
            elements.append(
                element(
                    3 + offset, role: .button, platformRole: "XCUIElementTypeCell", label: cell.label,
                    value: cell.value, y: 216 + Double(offset) * 52, height: 44
                )
            )
        }
        return elements
    }

    static func screen(
        readiness: PerceptionReadiness = .ready,
        generation: UInt64 = 4,
        mutationSequence: UInt64 = 7
    ) -> PerceptionSnapshot {
        PerceptionSnapshot(
            snapshotID: "snapshot-budget-\(mutationSequence)",
            projection: .agent,
            deviceID: deviceID,
            applicationID: applicationID,
            geometry: geometry,
            quality: .complete,
            truncated: false,
            keyboardVisible: false,
            readiness: readiness,
            elements: screenElements(),
            sessionID: sessionID,
            generation: generation,
            mutationSequence: mutationSequence,
            capturedAtMonotonicNanoseconds: 1_000_000_000,
            semanticFingerprint: String(repeating: "b", count: 64),
            metadata: metadata()
        )
    }

    private static func element(
        _ index: Int,
        role: PerceptionRole,
        platformRole: String,
        label: String,
        value: String? = nil,
        placeholder: String? = nil,
        y: Double,
        height: Double,
        heading: Bool? = nil,
        checkable: Bool? = nil,
        checked: Bool? = nil
    ) -> PerceptionElement {
        PerceptionElement(
            elementID: "element-\(index)",
            stableID: "stable-\(index)",
            index: index,
            depth: 0,
            role: role,
            platformRole: platformRole,
            label: label,
            value: value,
            placeholder: placeholder,
            frameInScreenPoints: .init(x: 16, y: y, width: 358, height: height),
            enabled: true,
            heading: heading,
            checkable: checkable,
            checked: checked
        )
    }

    // MARK: Action receipts

    static func timing() -> ActionTiming {
        ActionTiming(
            queueNanoseconds: 120_000,
            resolutionNanoseconds: 4_500_000,
            dispatchNanoseconds: 31_000_000,
            totalNanoseconds: 36_000_000
        )
    }

    private static func tapSummary() throws -> InputActionSummary {
        InputActionSummary(
            kind: .tap,
            scope: .element,
            application: .foreground,
            query: try ElementQuery(label: "Wi-Fi")
        )
    }

    private static func tapResolution() throws -> InputResolution {
        InputResolution(
            method: .nativeElement,
            point: try NormalizedPoint(x: 0.5, y: 0.30),
            frameInScreenPoints: .init(x: 16, y: 268, width: 358, height: 44),
            geometry: geometry,
            matchedBy: .exact
        )
    }

    /// A tap with `completion: change`: the receipt carries the terminal snapshot.
    static func tapWithWait(policy: InputCompletionPolicy) throws -> ActionReceipt {
        let before = screen(mutationSequence: 7)
        let after = screen(mutationSequence: 8)
        return ActionReceipt(
            actionID: actionID,
            deviceID: deviceID,
            sessionID: sessionID,
            generation: 4,
            sequence: 8,
            kind: .tap,
            scope: .element,
            outcome: .performed,
            action: try tapSummary(),
            resolution: try tapResolution(),
            timing: timing(),
            synchronization: SynchronizationResult(
                mode: policy.mode,
                signal: policy.signal,
                terminal: .changed,
                changed: true,
                observationCount: 3,
                baseline: before.reference,
                terminalSnapshot: after,
                visualBaseline: nil,
                terminalVisualObservation: nil,
                timing: SynchronizationTiming(
                    firstChangeNanoseconds: 180_000_000,
                    settleNanoseconds: 420_000_000,
                    totalNanoseconds: 450_000_000
                ),
                failureCode: nil
            ),
            metadata: metadata()
        )
    }

    /// The same tap with no wait (`dispatch`).
    static func tapDispatch() throws -> ActionReceipt {
        ActionReceipt(
            actionID: actionID,
            deviceID: deviceID,
            sessionID: sessionID,
            generation: 4,
            sequence: 8,
            kind: .tap,
            scope: .element,
            outcome: .performed,
            action: try tapSummary(),
            resolution: try tapResolution(),
            timing: timing(),
            metadata: metadata()
        )
    }

    // MARK: Synchronization wait

    static func settledWait(policy: InputCompletionPolicy) -> SynchronizationWaitResult {
        let snapshot = screen(mutationSequence: 9)
        return SynchronizationWaitResult(
            synchronization: SynchronizationResult(
                mode: policy.mode,
                signal: policy.signal,
                terminal: .settled,
                changed: true,
                observationCount: 5,
                baseline: snapshot.reference,
                terminalSnapshot: snapshot,
                visualBaseline: nil,
                terminalVisualObservation: nil,
                timing: SynchronizationTiming(
                    firstChangeNanoseconds: 150_000_000,
                    settleNanoseconds: 600_000_000,
                    totalNanoseconds: 640_000_000
                ),
                failureCode: nil
            ),
            metadata: metadata("budget-wait")
        )
    }

    // MARK: Scroll

    static func scrollResult(deviceID: String, applicationID: String) -> ScrollResult {
        ScrollResult(
            deviceID: deviceID,
            applicationID: applicationID,
            scroll: ScrollOutcome(swipes: 1, direction: .down, containerID: "node-4", reachedEnd: false),
            element: ElementWaitOutcome(
                until: .actionable,
                satisfied: true,
                state: .present,
                matchedBy: .exact,
                candidateCount: 1
            ),
            terminalSnapshot: screen(mutationSequence: 10),
            metadata: metadata("budget-scroll")
        )
    }

    // MARK: Devices

    /// Ten devices: six iOS simulators and four Android emulators; six booted, one in use.
    static func deviceList() -> DeviceList {
        let ios: [(name: String, runtime: String)] = [
            ("iPhone 17 Pro", "iOS 27.2"),
            ("iPhone 17", "iOS 27.2"),
            ("iPhone Air", "iOS 27.2"),
            ("iPhone 16e", "iOS 26.4"),
            ("iPad Pro 13-inch (M5)", "iPadOS 27.2"),
            ("iPad mini (A17 Pro)", "iPadOS 26.4"),
        ]
        let android: [(name: String, runtime: String)] = [
            ("Pixel 9", "Android 16 (API 36)"),
            ("Pixel 8a", "Android 15 (API 35)"),
            ("Pixel Tablet", "Android 15 (API 35)"),
            ("Pixel Fold", "Android 14 (API 34)"),
        ]
        let booted: Set<Int> = [0, 2, 3, 6, 7, 9]
        var devices: [DeviceDescriptor] = []
        for (index, entry) in ios.enumerated() {
            let uuid = "0000000\(index)-2222-3333-4444-555555555555"
            devices.append(
                descriptor(
                    id: "ios-simulator:\(uuid)", reference: String(uuid.prefix(8)), platform: .ios,
                    environment: .simulator, name: entry.name, runtime: entry.runtime,
                    started: booted.contains(index), inUse: index == 0, sequence: index
                )
            )
        }
        for (offset, entry) in android.enumerated() {
            let index = ios.count + offset
            let slug = entry.name.replacingOccurrences(of: " ", with: "_")
            devices.append(
                descriptor(
                    id: "android-emulator:\(slug)", reference: slug, platform: .android,
                    environment: .emulator, name: entry.name, runtime: entry.runtime,
                    started: booted.contains(index), inUse: false, sequence: index
                )
            )
        }
        return DeviceList(devices: devices, diagnostics: [], metadata: metadata("budget-devices"))
    }

    private static func descriptor(
        id: String,
        reference: String,
        platform: DevicePlatform,
        environment: DeviceEnvironment,
        name: String,
        runtime: String,
        started: Bool,
        inUse: Bool,
        sequence: Int
    ) -> DeviceDescriptor {
        DeviceDescriptor(
            deviceID: id,
            reference: reference,
            platform: platform,
            environment: environment,
            name: name,
            runtime: runtime,
            observedState: started ? .started : .stopped,
            bootIdentity: started ? "boot-\(reference)" : nil,
            sessionReadiness: started ? .ready : .notProbed,
            diagnostic: nil,
            observedMonotonicNanoseconds: 1_000 + UInt64(sequence),
            usage: inUse
                ? DeviceUsage(
                    state: .inUse,
                    requested: true,
                    clients: [DeviceUsageClient(kind: "mcp", instanceID: "mcp-budget", name: "Claude")]
                )
                : DeviceUsage.free
        )
    }

    // MARK: App launch

    static func appLaunchReceipt() -> ApplicationOperationReceipt {
        ApplicationOperationReceipt(
            operation: .launch,
            deviceID: deviceID,
            applicationID: applicationID,
            selectedApplicationID: applicationID,
            sessionID: sessionID,
            generation: 4,
            sequence: 6,
            metadata: metadata("budget-app")
        )
    }
}
