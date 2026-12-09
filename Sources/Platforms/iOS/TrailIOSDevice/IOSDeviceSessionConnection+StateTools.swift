import Foundation
import TrailLogging
import TrailRuntime

/// The device-state tools of this connection's generation: location, clipboard, accessibility settings and
/// performance. The generation implements them over the Rust library (`IDeviceGeneration`); one that does not (a
/// test fake) answers `unsupported`.
extension IOSDeviceSessionConnection: IOSDeviceStateToolsConnection {
    public func locationServices() throws -> any IOSDeviceLocationServices {
        try stateServices(IOSDeviceLocationServices.self, "location")
    }

    public func clipboardServices() throws -> any IOSDeviceClipboardServices {
        try stateServices(IOSDeviceClipboardServices.self, "clipboard")
    }

    public func configurationServices() throws -> any IOSDeviceConfigurationServices {
        try stateServices(IOSDeviceConfigurationServices.self, "settings")
    }

    public func performanceServices() throws -> any IOSDevicePerformanceServices {
        try stateServices(IOSDevicePerformanceServices.self, "performance")
    }

    public func regionalServices() throws -> any IOSDeviceRegionalServices {
        try stateServices(IOSDeviceRegionalServices.self, "regional")
    }

    public func screenViewportInPoints() async -> ScreenRect? {
        do {
            let geometry = try await screenGeometry()
            return uiGrid.withLock { $0 }?.viewport(for: geometry) ?? geometry.viewportInScreenPoints
        } catch {
            Self.logger.debug(
                "physical device screen viewport not readable",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    /// One frame of a VoiceOver gesture, its contacts in the screen geometry's space (the interface's, upright), like
    /// every other point input: they are turned to the portrait panel here. Sent as they were, VoiceOver's
    /// left-to-right flick on an iPad held sideways reached the panel as a vertical swipe.
    ///
    /// One contact goes out as the plain touch (down, moves, up): VoiceOver reads a one-contact 0x09 report as a
    /// finger resting on the screen, so `next` focused whatever sat under the finger; the plain touch is the
    /// flick, tap and double tap it reads (measured on an iPhone, iOS 27.3). Two to five contacts go out
    /// as the 0x09 report, the path VoiceOver reads for multi-finger gestures.
    /// A lift with no finger down sends nothing: nothing lands that nobody asked for.
    public func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        try Task.checkCancellation()
        try admitInput()
        defer { if !contacts.isEmpty && contacts.allSatisfy({ !$0.touching }) { activity.fire() } }
        let touching = contacts.contains(where: \.touching)
        let wasDown = voiceOverGestureDown.withLock { down in
            let was = down
            down = touching
            return was
        }
        if !wasDown && touching {
            await readInterfaceTurnForGesture(contactCount: contacts.count)
        }
        let panelContacts = try contacts.map { contact in
            IOSDeviceTouchContact(
                id: contact.id,
                touching: contact.touching,
                point: IOSDevicePanelPoint(normalized: panelPoint(fromScreen: try Self.normalized(contact.point)))
            )
        }
        let context: [TrailErrorDetail] = [.init(key: "contactCount", value: String(contacts.count))]
        do {
            do {
                try await sendVoiceOverFrame(panelContacts, wasDown: wasDown)
            } catch IOSDeviceInputFailure.rejected(let message)
                where !wasDown && touching && message.contains("already down") {
                // A `down` the device refuses as "already down" is a contact left down by an earlier gesture:
                // release it and send the frame once more; nothing reached the device by the refused send.
                Self.logger.debug(
                    "physical device voiceover touch down refused; releasing a stale contact",
                    ["device": .id(udid), "detail": .private(message)]
                )
                await releaseVoiceOverContacts(panelContacts, ifDown: true)
                try await sendVoiceOverFrame(panelContacts, wasDown: false)
            }
        } catch {
            // The device's contact state is unknown after a failed frame: the next gesture starts with a fresh down
            // (a `move` with no down before it does nothing on the device), and whatever the failed frame may have
            // left down, a lift included, is released here, so a refused or cut gesture never leaves the contact
            // stuck.
            voiceOverGestureDown.withLock { $0 = false }
            if case IOSDeviceInputFailure.tunnelLost = error {} else {
                await releaseVoiceOverContacts(panelContacts, ifDown: wasDown || touching)
            }
            throw touchError(error, delivered: 0, context: context)
        }
    }

    /// One frame to the device: the plain touch for one contact, the multi-contact report for two or more.
    private func sendVoiceOverFrame(_ panelContacts: [IOSDeviceTouchContact], wasDown: Bool) async throws {
        if panelContacts.count == 1, let contact = panelContacts.first {
            let phase: IOSDeviceTouchPhase
            switch (wasDown, contact.touching) {
            case (false, true): phase = .down
            case (true, true): phase = .move
            case (true, false): phase = .up
            case (false, false): return
            }
            try await generation.touch(phase: phase, point: contact.point)
        } else {
            try await generation.sendTouchContacts(panelContacts)
        }
    }

    /// Best-effort release of the contacts of a frame that failed, so the device's HID state never keeps a contact
    /// down. It runs detached: a cancelled gesture is the case that leaves a contact down, and a release inside the
    /// cancelled task would be refused. A failed release is only logged.
    private func releaseVoiceOverContacts(_ contacts: [IOSDeviceTouchContact], ifDown: Bool) async {
        guard ifDown, !contacts.isEmpty else { return }
        let generation = generation
        let udid = udid
        await Task.detached {
            do {
                if contacts.count == 1, let contact = contacts.first {
                    try await generation.touch(phase: .cancel, point: contact.point)
                } else {
                    try await generation.sendTouchContacts(
                        contacts.map { IOSDeviceTouchContact(id: $0.id, touching: false, point: $0.point) }
                    )
                }
            } catch {
                Self.logger.debug(
                    "physical device voiceover contact release after a failed frame failed",
                    ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }.value
    }

    /// One VoiceOver keyboard chord through the Universal Control keyboard (`IOSDeviceGeneration.keyChord`). The chord
    /// is not a point, so no screen geometry is read; a send cut after some reports may still have acted, which the
    /// failure message says (`outcome unknown`).
    public func sendKeyChord(_ usages: [UInt16]) async throws {
        try Task.checkCancellation()
        try admitInput()
        defer { activity.fire() }
        do {
            try await generation.keyChord(usages)
        } catch {
            throw touchError(error, delivered: 0, context: [.init(key: "keyCount", value: String(usages.count))])
        }
    }

    /// The first frame of a gesture reads how the interface is turned: a CLI call opens its own Session, so nothing
    /// has read it yet.
    private func readInterfaceTurnForGesture(contactCount: Int) async {
        do {
            _ = try await screenGeometry()
        } catch {
            Self.logger.debug(
                "physical device voiceover gesture could not read the interface turn",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
        }
        let turn = interfaceTurn.withLock { $0 }
        Self.logger.debug(
            "physical device voiceover gesture turn",
            [
                "device": .id(udid), "held": .private(turn.map { String(describing: $0.held) } ?? "unknown"),
                "uiLandscape": .private(turn.map { String($0.uiIsLandscape) } ?? "unknown"),
                "contacts": .public(contactCount),
            ]
        )
    }

    public var offeredServices: [String] { info.services }

    private func stateServices<Services>(_ type: Services.Type, _ name: String) throws -> Services {
        guard let services = generation as? Services else {
            throw IOSDeviceServiceFailure.unsupported("This physical device session has no \(name) tools.")
        }
        return services
    }
}

/// Puts back what the device-state tools of a physical iPhone changed. The Runtime calls it at the moments the
/// ledger defines (acquisition, end of the Session, daemon shutdown); what was recorded is written in the
/// provider that changed it (clipboard text, "no simulation", the raw wire value of an accessibility setting).
extension IOSDeviceSessionConnection: DeviceRestoring {
    private static let restoreLogger = TrailLogger(.ios, "device-restore")

    public func restore(_ entry: DeviceRestoreEntry) async throws {
        try Task.checkCancellation()
        do {
            try await restoreEntry(entry)
        } catch {
            // The coordinator keeps the entry and logs; this adds which kind failed, never the saved value.
            Self.restoreLogger.debug(
                "a restore entry could not be applied",
                ["key": .private(entry.key.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            throw error
        }
    }

    private func restoreEntry(_ entry: DeviceRestoreEntry) async throws {
        try await IOSDeviceStateRestorer.apply(entry, connection: self)
    }
}

/// Puts one ledger entry back through the state tools of a connection. Separate from the connection so it is tested
/// with a fake.
enum IOSDeviceStateRestorer {
    static func apply(_ entry: DeviceRestoreEntry, connection: any IOSDeviceStateToolsConnection) async throws {
        let decoder = JSONDecoder()
        if entry.key == .clipboardText {
            let original = try decoder.decode(IOSDeviceClipboardRestore.self, from: entry.original)
            try await connection.clipboardServices().writeClipboardText(original.text ?? "")
        } else if entry.key == .locationSimulation {
            try await connection.locationServices().clearSimulatedLocation()
        } else if entry.key == .screenReaderVoiceOver {
            let original = try decoder.decode(IOSDeviceVoiceOverRestore.self, from: entry.original)
            try await IOSDeviceConfigurationActions.setVoiceOver(original.enabled, try connection.deviceServices())
            IOSDeviceVoiceOverObservation.attached(to: connection).record(original.enabled)
        } else if entry.key.accessibilitySetting != nil {
            let original = try decoder.decode(IOSDeviceConfigurationRestore.self, from: entry.original)
            try await connection.configurationServices().applySetting(original.setting, valueJSON: original.valueJSON)
        } else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This physical device cannot undo that change.",
                details: [.init(key: "restoreKey", value: entry.key.rawValue)]
            )
        }
    }
}

private extension IOSDeviceSessionConnection {
    static func normalized(_ point: IOSDevicePanelPoint) throws -> NormalizedPoint {
        let maximum = Double(IOSDevicePanelPoint.maximum)
        return try NormalizedPoint(x: Double(point.x) / maximum, y: Double(point.y) / maximum)
    }
}
