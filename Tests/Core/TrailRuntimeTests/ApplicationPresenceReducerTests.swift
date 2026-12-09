import Testing
@testable import TrailRuntime

@Suite("Application presence reducer")
struct ApplicationPresenceReducerTests {
    private let target = "app.vivaz.target"
    private let other = "app.vivaz.other"

    @Test("The Home screen's own app is in front at Home and behind any app, never not running")
    func homeApplication() throws {
        let springBoard = "com.apple.springboard"
        let home = try ApplicationContextObservation(
            surface: .home,
            runState: ApplicationRunState(running: ["app.vivaz.sample"], complete: true),
            homeApplicationID: springBoard,
            generation: 1, sequence: 1, observedAtMonotonicNanoseconds: 1
        )
        let atHome = ApplicationPresenceReducer.reduce(
            selectedApplicationID: springBoard, previous: nil, observation: home
        )
        #expect(atHome.presence == .foreground)
        #expect(atHome.origin == .observed)

        let app = try ApplicationContextObservation(
            surface: .application("app.vivaz.sample"),
            homeApplicationID: springBoard,
            generation: 1, sequence: 2, observedAtMonotonicNanoseconds: 2
        )
        #expect(ApplicationPresenceReducer.reduce(
            selectedApplicationID: springBoard, previous: atHome, observation: app
        ).presence == .background)
    }

    @Test("Bootstrap composes the selected target with a foreground observation")
    func bootstrapForeground() throws {
        let result = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: nil,
            observation: try observation(
                surface: .application(target),
                evidence: .foreground(applicationID: target, instanceID: "pid-1"),
                sequence: 1
            )
        )

        #expect(result.targetApplicationID == target)
        #expect(result.targetApplicationInstanceID == "pid-1")
        #expect(result.presence == .foreground)
        #expect(result.observedSurface == .application(target))
        #expect(result.origin == .observed)
        #expect(result.hint == nil)
        #expect(result.revision == .init(generation: 1, sequence: 1))
        #expect(result.relaunched == false)
    }

    @Test("Push to Home infers background only after the target was foreground")
    func homeAfterForeground() throws {
        let foreground = try foregroundSnapshot(instanceID: "pid-1", sequence: 1)
        let result = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: foreground,
            observation: try observation(surface: .home, sequence: 2)
        )

        #expect(result.targetApplicationID == target)
        #expect(result.targetApplicationInstanceID == "pid-1")
        #expect(result.presence == .background)
        #expect(result.observedSurface == .home)
        #expect(result.origin == .inferred)
        #expect(result.hint == nil)
    }

    @Test("Bootstrap at Home or System UI does not invent target presence", arguments: [
        ApplicationSurface.home,
        .systemUI(owner: nil),
    ])
    func surfaceBootstrapIsUnknown(surface: ApplicationSurface) throws {
        let result = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: nil,
            observation: try observation(surface: surface, sequence: 1)
        )

        #expect(result.targetApplicationID == target)
        #expect(result.presence == .unknown)
        #expect(result.observedSurface == surface)
        #expect(result.origin == .unresolved)
    }

    @Test("System UI only produces obscured with explicit target evidence")
    func explicitObscured() throws {
        let foreground = try foregroundSnapshot(instanceID: "pid-1", sequence: 1)
        let unproven = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: foreground,
            observation: try observation(surface: .systemUI(owner: nil), sequence: 2)
        )
        #expect(unproven.presence == .unknown)
        #expect(unproven.origin == .unresolved)

        let proven = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: unproven,
            observation: try observation(
                surface: .systemUI(owner: nil),
                evidence: .obscured(applicationID: target, instanceID: "pid-1"),
                sequence: 3
            )
        )
        #expect(proven.presence == .obscured)
        #expect(proven.origin == .observed)
        #expect(proven.targetApplicationInstanceID == "pid-1")
    }

    @Test("Only explicit exit evidence marks the selected target not running")
    func explicitExit() throws {
        let foreground = try foregroundSnapshot(instanceID: "pid-1", sequence: 1)
        let unknown = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: foreground,
            observation: try observation(surface: .unknown, sequence: 2)
        )
        #expect(unknown.presence == .unknown)

        let exited = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: unknown,
            observation: try observation(
                surface: .unknown,
                evidence: .notRunning(applicationID: target, instanceID: "pid-1"),
                sequence: 3
            )
        )
        #expect(exited.targetApplicationID == target)
        #expect(exited.targetApplicationInstanceID == "pid-1")
        #expect(exited.presence == .notRunning)
        #expect(exited.origin == .observed)

        let laterUnknown = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: exited,
            observation: try observation(surface: .unknown, sequence: 4)
        )
        #expect(laterUnknown.presence == .notRunning)
        #expect(laterUnknown.origin == .preserved)
    }

    @Test("Another foreground app becomes a hint and never changes the selected target")
    func otherApplicationDoesNotRetarget() throws {
        let foreground = try foregroundSnapshot(instanceID: "pid-1", sequence: 1)
        let result = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: foreground,
            observation: try observation(
                surface: .application(other),
                evidence: .foreground(applicationID: other, instanceID: "pid-9"),
                sequence: 2
            )
        )

        #expect(result.targetApplicationID == target)
        #expect(result.targetApplicationInstanceID == "pid-1")
        #expect(result.presence == .background)
        #expect(result.origin == .inferred)
        #expect(result.observedSurface == .application(other))
        #expect(result.hint?.applicationID == other)
        #expect(result.hint?.instanceID == "pid-9")
        #expect(result.hint?.revision == .init(generation: 1, sequence: 2))
    }

    @Test("A new instance of the selected target is reported as a relaunch")
    func relaunchUpdatesInstance() throws {
        let foreground = try foregroundSnapshot(instanceID: "pid-1", sequence: 1)
        let result = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: foreground,
            observation: try observation(
                surface: .application(target),
                evidence: .foreground(applicationID: target, instanceID: "pid-2"),
                sequence: 2
            )
        )

        #expect(result.targetApplicationID == target)
        #expect(result.targetApplicationInstanceID == "pid-2")
        #expect(result.presence == .foreground)
        #expect(result.relaunched)
    }

    @Test("A nil authoritative target remains nil even when an app is observed")
    func nilTargetRemainsNil() throws {
        let result = ApplicationPresenceReducer.reduce(
            selectedApplicationID: nil,
            previous: nil,
            observation: try observation(
                surface: .application(other),
                evidence: .foreground(applicationID: other, instanceID: "pid-9"),
                sequence: 1
            )
        )

        #expect(result.targetApplicationID == nil)
        #expect(result.targetApplicationInstanceID == nil)
        #expect(result.presence == .unknown)
        #expect(result.origin == .unresolved)
        #expect(result.hint?.applicationID == other)
    }

    @Test("Older generations, older sequences, and duplicate revisions are ignored")
    func staleOrdering() throws {
        let current = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: nil,
            observation: try observation(
                surface: .application(target),
                evidence: .foreground(applicationID: target, instanceID: "pid-2"),
                generation: 2,
                sequence: 5
            )
        )
        let staleGeneration = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: current,
            observation: try observation(
                surface: .home,
                generation: 1,
                sequence: 99
            )
        )
        let staleSequence = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: current,
            observation: try observation(
                surface: .home,
                generation: 2,
                sequence: 4
            )
        )
        let duplicate = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: current,
            observation: try observation(
                surface: .home,
                generation: 2,
                sequence: 5
            )
        )

        #expect(staleGeneration == current)
        #expect(staleSequence == current)
        #expect(duplicate == current)
    }

    @Test("A complete run record tells a selection never seen run from one running behind")
    func runRecordAtHome() throws {
        let closed = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: nil,
            observation: try ApplicationContextObservation(
                surface: .home,
                runState: ApplicationRunState(running: [other], complete: true),
                generation: 1,
                sequence: 1,
                observedAtMonotonicNanoseconds: 10
            )
        )
        #expect(closed.presence == .notRunning)
        #expect(closed.origin == .observed)

        let behind = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: nil,
            observation: try ApplicationContextObservation(
                surface: .application(other),
                runState: ApplicationRunState(running: [target, other], complete: false),
                generation: 1,
                sequence: 1,
                observedAtMonotonicNanoseconds: 10
            )
        )
        #expect(behind.presence == .background)
        #expect(behind.hint?.applicationID == other)
    }

    @Test("An incomplete run record tells only what it saw; a system surface hides a running app")
    func incompleteRunRecord() throws {
        let unseen = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: nil,
            observation: try ApplicationContextObservation(
                surface: .home,
                runState: ApplicationRunState(running: [other], complete: false),
                generation: 1,
                sequence: 1,
                observedAtMonotonicNanoseconds: 10
            )
        )
        #expect(unseen.presence == .unknown)

        let underAlert = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: nil,
            observation: try ApplicationContextObservation(
                surface: .systemUI(owner: nil),
                runState: ApplicationRunState(running: [target], complete: true),
                generation: 1,
                sequence: 1,
                observedAtMonotonicNanoseconds: 10
            )
        )
        #expect(underAlert.presence == .unknown)

        let ended = ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: try foregroundSnapshot(instanceID: "pid-1", sequence: 1),
            observation: try ApplicationContextObservation(
                surface: .home,
                runState: ApplicationRunState(running: [], ended: [target], complete: false),
                generation: 1,
                sequence: 2,
                observedAtMonotonicNanoseconds: 20
            )
        )
        #expect(ended.presence == .notRunning)
    }

    private func foregroundSnapshot(
        instanceID: String,
        sequence: UInt64
    ) throws -> ApplicationPresenceSnapshot {
        ApplicationPresenceReducer.reduce(
            selectedApplicationID: target,
            previous: nil,
            observation: try observation(
                surface: .application(target),
                evidence: .foreground(applicationID: target, instanceID: instanceID),
                sequence: sequence
            )
        )
    }

    private func observation(
        surface: ApplicationSurface,
        evidence: ApplicationContextEvidence? = nil,
        generation: UInt64 = 1,
        sequence: UInt64,
        at: UInt64? = nil
    ) throws -> ApplicationContextObservation {
        try ApplicationContextObservation(
            surface: surface,
            evidence: evidence,
            generation: generation,
            sequence: sequence,
            observedAtMonotonicNanoseconds: at ?? sequence * 10
        )
    }
}
