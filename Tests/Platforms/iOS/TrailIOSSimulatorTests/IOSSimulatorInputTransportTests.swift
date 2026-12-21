import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("Input transport selection")
struct IOSSimulatorInputTransportSelectorTests {
    private static func selector(
        environment: [String: String] = [:],
        dtuhidd: Bool,
        coreSimulatorVersion: String?
    ) -> IOSSimulatorInputTransportSelector {
        IOSSimulatorInputTransportSelector(
            environment: environment,
            services: IOSSimulatorGuestServices(
                fileExists: { $0 == IOSSimulatorGuestServices.path(of: .digitizer) && dtuhidd },
                readPropertyList: { path in
                    guard path == IOSSimulatorGuestServices.coreSimulatorInfoPath,
                          let coreSimulatorVersion
                    else { return nil }
                    return ["CFBundleShortVersionString": coreSimulatorVersion]
                }
            )
        )
    }

    @Test("An Xcode 27 host drives dtuhidd")
    func xcode27HostUsesDTUHID() {
        let selection = Self.selector(dtuhidd: true, coreSimulatorVersion: "1174.20").select()
        #expect(selection.kind == .dtuhid)
        #expect(selection.reason == .dtuhiddPresent)
        #expect(selection.coreSimulatorVersion == "1174.20")
    }

    @Test("An Xcode 26 host has no dtuhidd at all and drives Indigo")
    func xcode26HostUsesIndigo() {
        let selection = Self.selector(dtuhidd: false, coreSimulatorVersion: "1051.17.7").select()
        #expect(selection.kind == .indigo)
        #expect(selection.reason == .dtuhiddMissing)
        #expect(selection.coreSimulatorVersion == "1051.17.7")
    }

    @Test("dtuhidd on disk under a CoreSimulator that predates it still drives Indigo")
    func disagreeingFactsUseIndigo() {
        let selection = Self.selector(dtuhidd: true, coreSimulatorVersion: "1051.17.7").select()
        #expect(selection.kind == .indigo)
        #expect(selection.reason == .coreSimulatorTooOld)
        // An unreadable CoreSimulator version is the same answer: take the older transport.
        let unreadable = Self.selector(dtuhidd: true, coreSimulatorVersion: nil).select()
        #expect(unreadable.kind == .indigo)
        #expect(unreadable.reason == .coreSimulatorTooOld)
    }

    @Test("idb's own gate sits between the two CoreSimulator versions")
    func gateSitsBetweenTheMeasuredVersions() {
        let minimum = IOSSimulatorInputTransportSelector.minimumCoreSimulatorVersion
        #expect(IOSSimulatorVersion("1051.17.7")! < minimum)
        #expect(IOSSimulatorVersion("1174.20")! >= minimum)
    }

    @Test("The override forces either transport, whatever the host looks like")
    func overrideForcesTransport() {
        let key = IOSSimulatorInputTransportSelector.overrideEnvironmentKey
        let forcedIndigo = Self.selector(
            environment: [key: "indigo"],
            dtuhidd: true,
            coreSimulatorVersion: "1174.20"
        ).select()
        #expect(forcedIndigo.kind == .indigo)
        #expect(forcedIndigo.reason == .overridden)

        let forcedDTU = Self.selector(
            environment: [key: "DTUHID"],
            dtuhidd: false,
            coreSimulatorVersion: "1051.17.7"
        ).select()
        #expect(forcedDTU.kind == .dtuhid)
        #expect(forcedDTU.reason == .overridden)
    }

    @Test("A name that is not a transport is ignored, not guessed at")
    func unknownOverrideIsIgnored() {
        let selection = Self.selector(
            environment: [IOSSimulatorInputTransportSelector.overrideEnvironmentKey: "magic"],
            dtuhidd: true,
            coreSimulatorVersion: "1174.20"
        ).select()
        #expect(selection.kind == .dtuhid)
        #expect(selection.reason == .dtuhiddPresent)
    }

    @Test("The factory builds the transport the selection names")
    func factoryHonoursSelection() {
        let indigo = IOSSimulatorInputTransportFactory.make(
            udid: "UDID",
            selection: .init(kind: .indigo, reason: .overridden, coreSimulatorVersion: nil)
        )
        #expect(indigo is IOSSimulatorIndigoTransport)
        let dtuhid = IOSSimulatorInputTransportFactory.make(
            udid: "UDID",
            selection: .init(kind: .dtuhid, reason: .overridden, coreSimulatorVersion: nil)
        )
        #expect(dtuhid is IOSSimulatorDTUHIDTransport)
    }
}

@Suite("What Indigo declines")
struct IOSSimulatorIndigoTransportTests {
    @Test("iPhone Duo is refused by name, not driven onto the wrong panel")
    func multiPanelIsRefused() async {
        let transport = IOSSimulatorIndigoTransport(udid: "UDID")
        await #expect(throws: TrailError.self) {
            try await transport.prepare(multiPanel: true)
        }
        do {
            try await transport.prepare(multiPanel: true)
            Issue.record("expected a typed refusal")
        } catch let error as TrailError {
            #expect(error.code == .inputUnsupported)
            #expect(error.message.contains("iPhone Duo"))
            #expect(error.message.contains("Xcode 27"))
        } catch {
            Issue.record("expected a TrailError, got \(error)")
        }
    }

    @Test("A multi-finger interactive gesture is refused typed until Indigo proves it")
    func multiFingerPointerIsRefused() async throws {
        let transport = IOSSimulatorIndigoTransport(udid: "UDID")
        let event = try InteractivePointerEvent(
            gestureID: "g",
            sequence: 1,
            phase: .began,
            points: [NormalizedPoint(x: 0.4, y: 0.5), NormalizedPoint(x: 0.6, y: 0.5)]
        )
        do {
            try await transport.performInteractivePointer(event, panel: nil, voiceOverReadsTouch: false)
            Issue.record("expected a typed refusal")
        } catch let error as TrailError {
            #expect(error.code == .inputUnsupported)
        }
    }
}

@Suite("Indigo live pointer with several fingers")
struct IOSSimulatorIndigoMultiFingerTests {
    @Test("A finger entering mid-gesture is refused typed before any write")
    func fingerEnteringIsRefused() async throws {
        let transport = IOSSimulatorIndigoTransport(udid: "UDID")
        let event = try InteractivePointerEvent(
            gestureID: "g",
            sequence: 2,
            contacts: [
                InteractivePointerContact(id: 0, phase: .moved, point: NormalizedPoint(x: 0.4, y: 0.5)),
                InteractivePointerContact(id: 1, phase: .began, point: NormalizedPoint(x: 0.6, y: 0.5)),
            ]
        )
        do {
            try await transport.performInteractivePointer(event, panel: nil, voiceOverReadsTouch: false)
            Issue.record("expected a typed refusal")
        } catch let error as TrailError {
            #expect(error.code == .inputUnsupported)
        }
    }
}

@Suite("Both transports plan input the same way")
struct IOSSimulatorInputPlanTests {
    @Test("Text becomes the same US keyboard usages for either transport")
    func keyboardPlan() throws {
        let plan = try IOSSimulatorInputPlan.keyboardPlan(for: "aA1 !")
        #expect(plan == [
            .init(usage: 0x04, shifted: false),
            .init(usage: 0x04, shifted: true),
            .init(usage: 0x1E, shifted: false),
            .init(usage: 0x2C, shifted: false),
            .init(usage: 0x1E, shifted: true),
        ])
    }

    @Test("A line break in text inserts one newline without submitting the field", arguments: ["\n", "\r", "\r\n"])
    func lineBreakInText(separator: String) throws {
        let plan = try IOSSimulatorInputPlan.keyboardPlan(for: "a\(separator)b")
        #expect(plan == [
            .init(usage: 0x04),
            .init(usage: 0x28, modifiers: [.option]),
            .init(usage: 0x05),
        ])
    }

    @Test("Text the US keyboard cannot represent is refused typed", arguments: ["🚀", "a–b", "10€", "“ok”", "ñ̃"])
    func unrepresentableText(text: String) {
        #expect(throws: TrailError.self) {
            try IOSSimulatorInputPlan.keyboardPlan(for: text)
        }
    }

    @Test("The refusal names the character, where it is, and the strategy that types it")
    func untypeableNamesTheCharacter() {
        do {
            _ = try IOSSimulatorInputPlan.keyboardPlan(for: "Olá 👍🏽 ok")
            Issue.record("An emoji must be refused.")
        } catch let error as TrailError {
            let details = Dictionary(uniqueKeysWithValues: error.details.map { ($0.key, $0.value) })
            #expect(error.code == .inputUnsupported)
            // One character: the emoji with its skin tone is never split.
            #expect(details["unsupportedCharacter"] == "👍🏽")
            #expect(details["characterOffset"] == "4")
            #expect(details["reason"] == "untypeable_character")
            // No alternative strategy is offered for text the keyboard cannot type.
            #expect(!error.message.contains("xcuitest"))
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test("Accented Latin letters are typed with the US dead keys, as a person would")
    func accentedLetters() throws {
        let option = IOSSimulatorInputPlan.Modifier.option
        // ç = ⌥C; ã = ⌥N, A; é = ⌥E, E; Ê = ⌥I, ⇧E; ü = ⌥U, U; à = ⌥`, A
        #expect(try IOSSimulatorInputPlan.keyboardPlan(for: "çãéÊüà") == [
            .init(usage: 0x06, modifiers: [option]),
            .init(usage: 0x11, modifiers: [option]), .init(usage: 0x04, shifted: false),
            .init(usage: 0x08, modifiers: [option]), .init(usage: 0x08, shifted: false),
            .init(usage: 0x0C, modifiers: [option]), .init(usage: 0x08, shifted: true),
            .init(usage: 0x18, modifiers: [option]), .init(usage: 0x18, shifted: false),
            .init(usage: 0x35, modifiers: [option]), .init(usage: 0x04, shifted: false),
        ])
        #expect(try IOSSimulatorInputPlan.keyboardPlan(for: "Ç") == [
            .init(usage: 0x06, modifiers: [option, .shift]),
        ])
    }

    @Test("A decomposed accent is the same letter as the precomposed one")
    func decomposedAccent() throws {
        #expect(
            try IOSSimulatorInputPlan.keyboardPlan(for: "e\u{0301}")
                == IOSSimulatorInputPlan.keyboardPlan(for: "é")
        )
    }

    private static func geometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 393, height: 852),
            scale: 3
        )
    }

    @Test("Keys and buttons resolve to nothing; points resolve to themselves")
    func resolution() throws {
        let geometry = try Self.geometry()
        #expect(IOSSimulatorInputPlan.resolution(for: .home, geometry: geometry) == nil)
        #expect(IOSSimulatorInputPlan.resolution(for: .pressKey(.return), geometry: geometry) == nil)
        let point = try NormalizedPoint(x: 0.25, y: 0.75)
        let tap = IOSSimulatorInputPlan.resolution(for: .tap(point: point), geometry: geometry)
        #expect(tap?.point == point)
        #expect(tap?.method == .explicitPoint)
    }

    @Test("A key with modifiers is one keystroke with the modifiers held around it")
    func keyWithModifiers() {
        #expect(IOSSimulatorInputPlan.keystroke(for: .return, modifiers: []) == .init(usage: 0x28))
        #expect(
            IOSSimulatorInputPlan.keystroke(for: .return, modifiers: [.shift])
                == .init(usage: 0x28, modifiers: [.shift])
        )
        #expect(
            IOSSimulatorInputPlan.keystroke(for: .arrowLeft, modifiers: [.command, .option, .control, .shift])
                == .init(usage: 0x50, modifiers: [.shift, .control, .option, .command])
        )
        #expect(IOSSimulatorInputPlan.Modifier.control.rawValue == 0xE0)
        #expect(IOSSimulatorInputPlan.Modifier.command.rawValue == 0xE3)
    }

    @Test("A button carries no contact point")
    func buttonsHaveNoPoints() throws {
        let points = try IOSSimulatorInputPlan.resolvedPoints(
            for: .home,
            geometry: try Self.geometry()
        )
        #expect(points.start == CGPoint(x: 0, y: 0))
        #expect(points.end == CGPoint(x: 0, y: 0))
    }
}

@Suite("Input transport HID recovery")
struct IOSSimulatorHIDRecoveryDecisionTests {
    @Test("Indigo discards its client when the device state reads other than Booted")
    func indigoRecreatesOutsideBooted() {
        let booted = IOSSimulatorCoreSimulatorDevice.bootedState
        #expect(!IOSSimulatorIndigoTransport.clientNeedsRecreation(deviceState: booted))
        #expect(IOSSimulatorIndigoTransport.clientNeedsRecreation(deviceState: booted - 1))
        #expect(IOSSimulatorIndigoTransport.clientNeedsRecreation(deviceState: booted + 1))
        #expect(!IOSSimulatorIndigoTransport.clientNeedsRecreation(deviceState: nil))
    }

    @Test("dtuhid rebuilds a stale reused connection once, never a fresh or cancelled one")
    func dtuhidReconnectDecision() {
        let notReady = TrailError(code: .deviceNotReady, message: "stale", retryable: true)
        #expect(IOSSimulatorDTUHIDTransport.shouldReconnect(reusedConnection: true, alreadyReconnected: false, error: notReady))
        #expect(!IOSSimulatorDTUHIDTransport.shouldReconnect(reusedConnection: false, alreadyReconnected: false, error: notReady))
        #expect(!IOSSimulatorDTUHIDTransport.shouldReconnect(reusedConnection: true, alreadyReconnected: true, error: notReady))
        #expect(!IOSSimulatorDTUHIDTransport.shouldReconnect(reusedConnection: true, alreadyReconnected: false, error: CancellationError()))
        let other = TrailError(code: .invalidArgument, message: "x")
        #expect(!IOSSimulatorDTUHIDTransport.shouldReconnect(reusedConnection: true, alreadyReconnected: false, error: other))
    }
}
