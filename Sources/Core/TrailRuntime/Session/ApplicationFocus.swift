/// One observed surface for the whole operation, including each scroll and retry.
struct ApplicationFocus: Sendable {
    let identifier: String
    let context: SessionApplicationContext?
    let revision: ApplicationContextRevision?

    func check() async throws {
        guard let context, let revision else { return }
        let current = await context.snapshot()
        guard current.health == .healthy, current.generation == revision.generation,
              current.sequence == revision.sequence, current.focusedOwner == identifier
        else {
            throw TrailError(
                code: .applicationContextChanged,
                message: "Focus changed during the operation. Read the screen again.",
                details: [.init(key: "expected", value: identifier), .init(key: "observed", value: current.surface.diagnosticValue)]
            )
        }
    }
}

extension ApplicationContextSnapshot {
    var focusedOwner: String? {
        switch surface {
        case let .application(id): id
        case let .systemUI(owner): owner
        case .home: homeApplicationID
        case .unknown: nil
        }
    }

    func focus(requested: String?, reading: Bool, context: SessionApplicationContext) throws -> ApplicationFocus {
        let expected = requested ?? (reading ? nil : selectedApplicationID)
        let allowsSurface = switch surface {
        case .application: true
        case .systemUI, .home: reading || requested != nil
        case .unknown: false
        }
        guard health == .healthy, let generation, let sequence, allowsSurface,
              let owner = focusedOwner, expected == nil || expected == owner
        else {
            var details = [TrailErrorDetail(key: "observed", value: focusedOwner ?? surface.diagnosticValue)]
            if let expected { details.append(.init(key: "expected", value: expected)) }
            details += surface.foregroundApplicationDetail(otherThan: expected)
            throw TrailError(
                code: .applicationNotForeground,
                message: "Cannot confirm the focused app. Read the screen and specify the app to target.",
                details: details
            )
        }
        return ApplicationFocus(identifier: owner, context: context, revision: .init(generation: generation, sequence: sequence))
    }
}

extension DeviceSessionAccess {
    func validateReference(_ query: ElementQuery?, applicationID: String) throws {
        guard let screen = query?.referenceScreen else { return }
        guard screen.deviceID == deviceID, screen.sessionID == sessionID, screen.generation == generation,
              screen.applicationID == applicationID
        else {
            throw TrailError(
                code: .targetNotFound,
                message: "The reference belongs to a different screen. Read the snapshot again.",
                details: [.init(key: "reason", value: "stale_ref")]
            )
        }
    }
}
