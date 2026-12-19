/// One observed surface for the whole operation, including each scroll and retry.
struct ApplicationFocus: Sendable {
    let identifier: String
    let context: SessionApplicationContext?
    let revision: ApplicationContextRevision?
    /// Only for an explicit action on a system surface. The selection belongs to the caller.
    var returnApplicationID: String?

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
        var focus = ApplicationFocus(identifier: owner, context: context, revision: .init(generation: generation, sequence: sequence))
        if case .systemUI = surface, !reading, requested == owner, selectedApplicationID != owner,
           applicationPresence?.presence != .notRunning {
            focus.returnApplicationID = selectedApplicationID
        }
        return focus
    }
}

/// A tap can close the system dialog it targeted. Only the post-dispatch reads can follow
/// that transition. Once the selected app returns, all remaining reads use its focus fence.
actor SystemSurfaceCompletion {
    private let context: SessionApplicationContext
    private let selection: ApplicationSelectionKey
    private let revision: ApplicationContextRevision
    private let owner: String
    private let applicationID: String
    private var returned: ApplicationFocus?

    init?(focus: ApplicationFocus?, action: InputAction, selection: ApplicationSelectionKey) {
        guard case .element(.tap) = action, let focus, let context = focus.context,
              let revision = focus.revision, let applicationID = focus.returnApplicationID
        else { return nil }
        self.context = context
        self.selection = selection
        self.revision = revision
        self.owner = focus.identifier
        self.applicationID = applicationID
    }

    func capture(
        _ read: @Sendable (PerceptionRequest) async throws -> PerceptionSnapshot
    ) async throws -> PerceptionSnapshot {
        let app: ApplicationFocus
        if let returned {
            app = returned
        } else {
            do {
                let dialog = try await read(PerceptionRequest(applicationID: owner))
                if let overlay = ElementQueryResolver.systemOverlayOwner(in: dialog), overlay != owner {
                    throw contextChanged
                }
                return dialog
            } catch let error as TrailError where error.code == .applicationNotForeground {
                let current = try await context.operationSnapshot(for: selection, requested: applicationID)
                if current.generation == revision.generation, current.surface == .systemUI(owner: owner) {
                    // The accessibility windows can change before the activity stack catches up.
                    throw error
                }
                guard current.health == .healthy, current.generation == revision.generation,
                      let sequence = current.sequence, sequence > revision.sequence,
                      current.selectedApplicationID == applicationID, current.surface == .application(applicationID),
                      current.applicationPresence?.presence == .foreground,
                      current.applicationPresence?.relaunched == false
                else { throw contextChanged }
                app = try current.focus(requested: applicationID, reading: true, context: context)
                returned = app
            }
        }
        try await app.check()
        let snapshot = try await read(PerceptionRequest(applicationID: applicationID))
        try await app.check()
        guard ElementQueryResolver.systemOverlayOwner(in: snapshot) == nil else { throw contextChanged }
        return snapshot
    }

    private var contextChanged: TrailError {
        TrailError(code: .applicationContextChanged, message: "Focus changed during the operation. Read the screen again.")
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
