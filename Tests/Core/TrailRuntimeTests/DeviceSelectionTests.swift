import Testing
@testable import TrailRuntime

struct DeviceSelectionTests {
    @Test("Command option has precedence over the environment and discovery")
    func commandOptionWins() throws {
        let option = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "option")
        let environment = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "environment")

        let selection = try DeviceSelector.select(
            commandOption: option,
            processEnvironment: environment,
            from: []
        )

        #expect(selection.deviceID == option)
        #expect(selection.source == .commandOption)
    }

    @Test("Process environment has precedence over inferred discovery")
    func environmentWins() throws {
        let environment = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "environment")

        let selection = try DeviceSelector.select(
            commandOption: nil,
            processEnvironment: environment,
            from: []
        )

        #expect(selection.deviceID == environment)
        #expect(selection.source == .processEnvironment)
    }

    @Test("The sole started device is inferred without probing it")
    func infersSoleStartedDevice() throws {
        let stopped = try descriptor(nativeID: "stopped", state: .stopped)
        let started = try descriptor(nativeID: "started", state: .started)

        let selection = try DeviceSelector.select(
            commandOption: nil,
            processEnvironment: nil,
            from: [stopped, started]
        )

        #expect(selection.deviceID == started.deviceID)
        #expect(selection.source == .soleStartedDevice)
    }

    @Test("No started device is a typed absence")
    func noCandidate() throws {
        let stopped = try descriptor(nativeID: "stopped", state: .stopped)

        do {
            _ = try DeviceSelector.select(
                commandOption: nil,
                processEnvironment: nil,
                from: [stopped]
            )
            Issue.record("Selection should have failed")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotFound)
        }
    }

    @Test("Multiple started devices produce sorted ambiguity details")
    func ambiguousCandidates() throws {
        let second = try descriptor(nativeID: "B", state: .started)
        let first = try descriptor(nativeID: "A", state: .started)

        do {
            _ = try DeviceSelector.select(
                commandOption: nil,
                processEnvironment: nil,
                from: [second, first]
            )
            Issue.record("Selection should have failed")
        } catch let error as TrailError {
            #expect(error.code == .deviceAmbiguous)
            #expect(error.details.map(\.value) == [first.deviceID.rawValue, second.deviceID.rawValue])
        }
    }

    private func descriptor(
        nativeID: String,
        state: DeviceObservedState
    ) throws -> DeviceDescriptor {
        let id = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
        return try DeviceDescriptor(
            deviceID: id,
            platform: .iOS,
            environment: .simulator,
            name: nativeID,
            runtime: "iOS",
            observedState: state,
            bootIdentity: state == .started ? "boot-\(nativeID)" : nil,
            observedMonotonicNanoseconds: 1
        )
    }
}
