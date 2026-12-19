import Testing
@testable import TrailRuntime

@Suite("Human device references")
struct DeviceReferenceTests {
    @Test("References are deterministic and namespace-sensitive")
    func deterministicReferences() throws {
        let devices = try [
            device(namespace: .iOSSimulator, nativeID: "shared", name: "iPhone"),
            device(namespace: .androidEmulator, nativeID: "shared", name: "Pixel"),
        ]
        let catalog = DeviceReferenceCatalog()

        let first = try catalog.references(for: devices)
        let second = try catalog.references(for: Array(devices.reversed()))

        #expect(first == second)
        #expect(first.count == 2)
        #expect(Set(first.values).count == 2)
        #expect(first.values.allSatisfy { $0.count >= 8 })
    }

    @Test("A forced collision extends display references")
    func collisionExtension() throws {
        let first = try device(namespace: .iOSSimulator, nativeID: "one", name: "iPhone One")
        let second = try device(namespace: .iOSSimulator, nativeID: "two", name: "iPhone Two")
        let catalog = DeviceReferenceCatalog(
            defaultDisplayLength: 8,
            minimumAcceptedLength: 4,
            digester: FakeDigest(values: [
                first.deviceID.rawValue: "12345678a" + String(repeating: "0", count: 55),
                second.deviceID.rawValue: "12345678b" + String(repeating: "0", count: 55),
            ])
        )

        let references = try catalog.references(for: [first, second])

        #expect(references[first.deviceID] == "12345678a")
        #expect(references[second.deviceID] == "12345678b")
        #expect(try catalog.resolve("12345678a", from: [first, second]) == first)
        #expect(throws: TrailError.self) {
            _ = try catalog.resolve("1234", from: [first, second])
        }
    }

    @Test(
        "Selectors accept canonical ID, unique name and unique platform",
        arguments: ["canonical", "name", "platform"]
    )
    func selectorForms(kind: String) throws {
        let ios = try device(namespace: .iOSSimulator, nativeID: "ios", name: "iPhone 17")
        let android = try device(namespace: .androidEmulator, nativeID: "android", name: "Pixel 9")
        let selector = switch kind {
        case "canonical": ios.deviceID.rawValue
        case "name": ios.name
        default: DevicePlatform.iOS.rawValue
        }

        #expect(try DeviceReferenceCatalog().resolve(selector, from: [ios, android]) == ios)
    }

    @Test(
        "The lifecycle scope names a stopped device; the Session scope refuses it as not started",
        arguments: ["canonical", "reference", "name", "platform"]
    )
    func lifecycleScopeAdmitsStoppedDevices(kind: String) throws {
        let stopped = try device(
            namespace: .iOSSimulator,
            nativeID: "stopped",
            name: "iPhone 17 Pro",
            observedState: .stopped
        )
        let android = try device(namespace: .androidEmulator, nativeID: "android", name: "Pixel 9")
        let catalog = DeviceReferenceCatalog()
        let reference = try #require(try catalog.references(for: [stopped, android])[stopped.deviceID])
        let selector = switch kind {
        case "canonical": stopped.deviceID.rawValue
        case "reference": reference
        case "name": stopped.name
        default: DevicePlatform.iOS.rawValue
        }

        #expect(try catalog.resolve(selector, from: [stopped, android], scope: .discovered) == stopped)
        // Any form of the selector says the device is there but not started, never that it is unknown.
        let error = #expect(throws: TrailError.self) {
            _ = try catalog.resolve(selector, from: [stopped, android])
        }
        #expect(error?.code == .deviceNotReady)
        #expect(error?.details.contains(.init(key: "deviceId", value: stopped.deviceID.rawValue)) == true)
    }

    @Test("A missing canonical ID cannot select another device by name")
    func missingCanonicalID() throws {
        let original = try device(namespace: .iOSSimulator, nativeID: "one", name: "Example")
        let selector = original.deviceID.rawValue
        let replacement = try device(namespace: .iOSSimulator, nativeID: "two", name: selector)
        let catalog = DeviceReferenceCatalog()

        for scope in [DeviceSelectionScope.started, .discovered] {
            #expect(try catalog.resolve(selector, from: [replacement, original], scope: scope) == original)
            let error = #expect(throws: TrailError.self) {
                try catalog.resolve(selector, from: [replacement], scope: scope)
            }
            #expect(error?.code == .deviceNotFound)
        }
    }

    @Test("Platform and name ambiguity never select the first device")
    func ambiguity() throws {
        let devices = try [
            device(namespace: .iOSSimulator, nativeID: "one", name: "iPhone"),
            device(namespace: .iOSSimulator, nativeID: "two", name: "iPhone"),
        ]

        for selector in ["ios", "iPhone"] {
            do {
                _ = try DeviceReferenceCatalog().resolve(selector, from: devices)
                Issue.record("Expected ambiguity for \(selector)")
            } catch let error as TrailError {
                #expect(error.code == .deviceAmbiguous)
            }
        }
    }

    @Test("Selection precedence remains option, environment, sole started")
    func precedence() throws {
        let ios = try device(namespace: .iOSSimulator, nativeID: "ios", name: "iPhone 17")
        let android = try device(namespace: .androidEmulator, nativeID: "android", name: "Pixel 9")

        let option = try DeviceSelector.select(
            commandOption: "ios",
            processEnvironment: "android",
            from: [ios, android]
        )
        #expect(option.deviceID == ios.deviceID)
        #expect(option.source == .commandOption)

        let environment = try DeviceSelector.select(
            commandOption: nil as String?,
            processEnvironment: "android",
            from: [ios, android]
        )
        #expect(environment.deviceID == android.deviceID)
        #expect(environment.source == .processEnvironment)

        let sole = try DeviceSelector.select(
            commandOption: nil as String?,
            processEnvironment: nil,
            from: [ios]
        )
        #expect(sole.deviceID == ios.deviceID)
        #expect(sole.source == .soleStartedDevice)
    }

    private func device(
        namespace: DeviceNamespace,
        nativeID: String,
        name: String,
        observedState: DeviceObservedState = .started
    ) throws -> DeviceDescriptor {
        let platform: DevicePlatform = namespace == .iOSSimulator ? .iOS : .android
        let environment: DeviceEnvironment = namespace == .iOSSimulator ? .simulator : .emulator
        return try DeviceDescriptor(
            deviceID: DeviceID(namespace: namespace, nativeIdentifier: nativeID),
            platform: platform,
            environment: environment,
            name: name,
            runtime: "test",
            observedState: observedState,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1
        )
    }
}

private struct FakeDigest: DeviceReferenceDigesting {
    let values: [String: String]

    func digest(_ canonicalDeviceID: String) -> String {
        values[canonicalDeviceID] ?? String(repeating: "f", count: 64)
    }
}
