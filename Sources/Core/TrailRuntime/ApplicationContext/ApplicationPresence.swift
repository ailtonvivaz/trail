public enum ApplicationPresence: String, Sendable, Hashable {
    /// On screen with focus.
    case foreground
    /// On screen without focus: another application beside it has the focus (split screen).
    case visible
    case obscured
    case background
    case notRunning
    case unknown
}

/// Typed evidence carried by the existing session-owned application-context observation.
/// The visible surface remains separate because Home or System UI does not, by itself, prove
/// whether the selected application is alive, backgrounded, or obscured.
public enum ApplicationContextEvidence: Sendable, Hashable {
    case foreground(applicationID: String, instanceID: String?)
    case obscured(applicationID: String, instanceID: String?)
    case background(applicationID: String, instanceID: String?)
    case notRunning(applicationID: String, instanceID: String?)
    case home
    case systemUI(owner: String?)
    case unknown(reason: String?)
}

public struct ApplicationContextRevision: Sendable, Hashable, Comparable {
    public let generation: UInt64
    public let sequence: UInt64

    public init(generation: UInt64, sequence: UInt64) {
        self.generation = generation
        self.sequence = sequence
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.generation < rhs.generation
            || (lhs.generation == rhs.generation && lhs.sequence < rhs.sequence)
    }
}

public enum ApplicationPresenceOrigin: String, Sendable, Hashable {
    /// The platform explicitly reported the selected application's state.
    case observed
    /// The selected application was previously foreground and a later surface proved it left.
    case inferred
    /// A stronger earlier fact remains valid because the latest observation cannot disprove it.
    case preserved
    /// No observation establishes the selected application's relationship to the visible surface.
    case unresolved
}

/// Another observed application. This is an offer to change the selected target, never a target
/// change by itself.
public struct ApplicationPresenceHint: Sendable, Hashable {
    public let applicationID: String
    public let instanceID: String?
    public let revision: ApplicationContextRevision
    public let observedAtMonotonicNanoseconds: UInt64

    public init(
        applicationID: String,
        instanceID: String?,
        revision: ApplicationContextRevision,
        observedAtMonotonicNanoseconds: UInt64
    ) {
        self.applicationID = applicationID
        self.instanceID = instanceID
        self.revision = revision
        self.observedAtMonotonicNanoseconds = observedAtMonotonicNanoseconds
    }
}

/// Runtime-internal public snapshot. It is intentionally not a wire model: daemon and Client
/// exposure are a later contract slice.
public struct ApplicationPresenceSnapshot: Sendable, Hashable {
    public let targetApplicationID: String?
    public let targetApplicationInstanceID: String?
    public let presence: ApplicationPresence
    public let observedSurface: ApplicationSurface
    public let origin: ApplicationPresenceOrigin
    public let hint: ApplicationPresenceHint?
    public let revision: ApplicationContextRevision
    public let observedAtMonotonicNanoseconds: UInt64
    public let relaunched: Bool

    public init(
        targetApplicationID: String?,
        targetApplicationInstanceID: String?,
        presence: ApplicationPresence,
        observedSurface: ApplicationSurface,
        origin: ApplicationPresenceOrigin,
        hint: ApplicationPresenceHint?,
        revision: ApplicationContextRevision,
        observedAtMonotonicNanoseconds: UInt64,
        relaunched: Bool
    ) {
        self.targetApplicationID = targetApplicationID
        self.targetApplicationInstanceID = targetApplicationInstanceID
        self.presence = presence
        self.observedSurface = observedSurface
        self.origin = origin
        self.hint = hint
        self.revision = revision
        self.observedAtMonotonicNanoseconds = observedAtMonotonicNanoseconds
        self.relaunched = relaunched
    }
}

public enum ApplicationPresenceReducer {
    public static func reduce(
        selectedApplicationID: String?,
        previous: ApplicationPresenceSnapshot?,
        observation: ApplicationContextObservation
    ) -> ApplicationPresenceSnapshot {
        let revision = observation.revision
        let previousForTarget = previous.flatMap { snapshot in
            snapshot.targetApplicationID == selectedApplicationID ? snapshot : nil
        }

        if let previous, revision < previous.revision {
            if let previousForTarget { return previousForTarget }
            return retargeted(selectedApplicationID: selectedApplicationID, from: previous)
        }
        if let previousForTarget, revision == previousForTarget.revision {
            return previousForTarget
        }

        // The Home screen's own application (reading the Home to open an app from it) always
        // runs: in front while Home shows, behind anything else.
        if let selectedApplicationID, selectedApplicationID == observation.homeApplicationID {
            let atHome = observation.surface == .home
            return snapshot(
                targetApplicationID: selectedApplicationID,
                instanceID: previousForTarget?.targetApplicationInstanceID,
                presence: atHome ? .foreground : .background,
                origin: .observed,
                hint: nil,
                previousInstanceID: previousForTarget?.targetApplicationInstanceID,
                observation: observation
            )
        }

        guard let selectedApplicationID else {
            return ApplicationPresenceSnapshot(
                targetApplicationID: nil,
                targetApplicationInstanceID: nil,
                presence: .unknown,
                observedSurface: observation.surface,
                origin: .unresolved,
                hint: hint(from: observation),
                revision: revision,
                observedAtMonotonicNanoseconds: observation.observedAtMonotonicNanoseconds,
                relaunched: false
            )
        }

        let priorInstanceID = previousForTarget?.targetApplicationInstanceID
        switch observation.evidence {
        case let .foreground(applicationID, instanceID):
            guard applicationID == selectedApplicationID else {
                if observation.visibleApplicationIDs.contains(selectedApplicationID) {
                    return snapshot(
                        targetApplicationID: selectedApplicationID,
                        instanceID: priorInstanceID,
                        presence: .visible,
                        origin: .observed,
                        hint: nil,
                        previousInstanceID: priorInstanceID,
                        observation: observation
                    )
                }
                return otherApplication(
                    applicationID: applicationID,
                    instanceID: instanceID,
                    selectedApplicationID: selectedApplicationID,
                    previous: previousForTarget,
                    observation: observation
                )
            }
            let resolvedInstanceID = instanceID ?? priorInstanceID
            return snapshot(
                targetApplicationID: selectedApplicationID,
                instanceID: resolvedInstanceID,
                presence: .foreground,
                origin: .observed,
                hint: nil,
                previousInstanceID: priorInstanceID,
                observation: observation
            )

        case let .obscured(applicationID, instanceID):
            guard applicationID == selectedApplicationID else {
                return preserving(
                    selectedApplicationID: selectedApplicationID,
                    previous: previousForTarget,
                    observation: observation
                )
            }
            return snapshot(
                targetApplicationID: selectedApplicationID,
                instanceID: instanceID ?? priorInstanceID,
                presence: .obscured,
                origin: .observed,
                hint: nil,
                previousInstanceID: priorInstanceID,
                observation: observation
            )

        case let .background(applicationID, instanceID):
            guard applicationID == selectedApplicationID else {
                return preserving(
                    selectedApplicationID: selectedApplicationID,
                    previous: previousForTarget,
                    observation: observation
                )
            }
            return snapshot(
                targetApplicationID: selectedApplicationID,
                instanceID: instanceID ?? priorInstanceID,
                presence: .background,
                origin: .observed,
                hint: nil,
                previousInstanceID: priorInstanceID,
                observation: observation
            )

        case let .notRunning(applicationID, instanceID):
            guard applicationID == selectedApplicationID else {
                return preserving(
                    selectedApplicationID: selectedApplicationID,
                    previous: previousForTarget,
                    observation: observation
                )
            }
            return snapshot(
                targetApplicationID: selectedApplicationID,
                instanceID: instanceID ?? priorInstanceID,
                presence: .notRunning,
                origin: .observed,
                hint: nil,
                previousInstanceID: priorInstanceID,
                observation: observation
            )

        case .home:
            return surfaceWithoutApplication(
                selectedApplicationID: selectedApplicationID,
                previous: previousForTarget,
                observation: observation,
                canInferBackground: true
            )

        case .systemUI:
            return surfaceWithoutApplication(
                selectedApplicationID: selectedApplicationID,
                previous: previousForTarget,
                observation: observation,
                canInferBackground: false
            )

        case .unknown:
            return unknown(
                selectedApplicationID: selectedApplicationID,
                previous: previousForTarget,
                observation: observation
            )
        }
    }
}

private extension ApplicationPresenceReducer {
    static func retargeted(
        selectedApplicationID: String?,
        from previous: ApplicationPresenceSnapshot
    ) -> ApplicationPresenceSnapshot {
        let observedApplicationID: String?
        if case let .application(applicationID) = previous.observedSurface {
            observedApplicationID = applicationID
        } else {
            observedApplicationID = nil
        }
        let hint: ApplicationPresenceHint? = observedApplicationID.flatMap { applicationID in
            guard applicationID != selectedApplicationID else { return nil }
            let instanceID = previous.targetApplicationID == applicationID
                ? previous.targetApplicationInstanceID
                : previous.hint?.instanceID
            return ApplicationPresenceHint(
                applicationID: applicationID,
                instanceID: instanceID,
                revision: previous.revision,
                observedAtMonotonicNanoseconds: previous.observedAtMonotonicNanoseconds
            )
        }
        return ApplicationPresenceSnapshot(
            targetApplicationID: selectedApplicationID,
            targetApplicationInstanceID: nil,
            presence: .unknown,
            observedSurface: previous.observedSurface,
            origin: .unresolved,
            hint: hint,
            revision: previous.revision,
            observedAtMonotonicNanoseconds: previous.observedAtMonotonicNanoseconds,
            relaunched: false
        )
    }

    static func otherApplication(
        applicationID: String,
        instanceID: String?,
        selectedApplicationID: String,
        previous: ApplicationPresenceSnapshot?,
        observation: ApplicationContextObservation
    ) -> ApplicationPresenceSnapshot {
        let presence: ApplicationPresence
        let origin: ApplicationPresenceOrigin
        if let running = observation.runState?.isRunning(selectedApplicationID) {
            presence = running ? .background : .notRunning
            origin = .observed
        } else if previous?.presence == .foreground || previous?.presence == .visible {
            presence = .background
            origin = .inferred
        } else if let previous, previous.presence == .background || previous.presence == .notRunning {
            presence = previous.presence
            origin = .preserved
        } else {
            presence = .unknown
            origin = .unresolved
        }
        let hint = ApplicationPresenceHint(
            applicationID: applicationID,
            instanceID: instanceID,
            revision: observation.revision,
            observedAtMonotonicNanoseconds: observation.observedAtMonotonicNanoseconds
        )
        return snapshot(
            targetApplicationID: selectedApplicationID,
            instanceID: previous?.targetApplicationInstanceID,
            presence: presence,
            origin: origin,
            hint: hint,
            previousInstanceID: previous?.targetApplicationInstanceID,
            observation: observation
        )
    }

    static func surfaceWithoutApplication(
        selectedApplicationID: String,
        previous: ApplicationPresenceSnapshot?,
        observation: ApplicationContextObservation,
        canInferBackground: Bool
    ) -> ApplicationPresenceSnapshot {
        let presence: ApplicationPresence
        let origin: ApplicationPresenceOrigin
        // A system surface may sit over the selection, so there only an ended run is evidence.
        let running = observation.runState?.isRunning(selectedApplicationID)
        if let running, canInferBackground || !running {
            presence = running ? .background : .notRunning
            origin = .observed
        } else if canInferBackground, previous?.presence == .foreground || previous?.presence == .visible {
            presence = .background
            origin = .inferred
        } else if let previous, previous.presence == .background || previous.presence == .notRunning {
            presence = previous.presence
            origin = .preserved
        } else {
            presence = .unknown
            origin = .unresolved
        }
        return snapshot(
            targetApplicationID: selectedApplicationID,
            instanceID: previous?.targetApplicationInstanceID,
            presence: presence,
            origin: origin,
            hint: nil,
            previousInstanceID: previous?.targetApplicationInstanceID,
            observation: observation
        )
    }

    static func unknown(
        selectedApplicationID: String,
        previous: ApplicationPresenceSnapshot?,
        observation: ApplicationContextObservation
    ) -> ApplicationPresenceSnapshot {
        let preservesStrongerEvidence = previous?.presence == .background
            || previous?.presence == .notRunning
        if observation.runState?.isRunning(selectedApplicationID) == false {
            return snapshot(
                targetApplicationID: selectedApplicationID,
                instanceID: previous?.targetApplicationInstanceID,
                presence: .notRunning,
                origin: .observed,
                hint: nil,
                previousInstanceID: previous?.targetApplicationInstanceID,
                observation: observation
            )
        }
        return snapshot(
            targetApplicationID: selectedApplicationID,
            instanceID: previous?.targetApplicationInstanceID,
            presence: preservesStrongerEvidence ? (previous?.presence ?? .unknown) : .unknown,
            origin: preservesStrongerEvidence ? .preserved : .unresolved,
            hint: nil,
            previousInstanceID: previous?.targetApplicationInstanceID,
            observation: observation
        )
    }

    static func preserving(
        selectedApplicationID: String,
        previous: ApplicationPresenceSnapshot?,
        observation: ApplicationContextObservation
    ) -> ApplicationPresenceSnapshot {
        snapshot(
            targetApplicationID: selectedApplicationID,
            instanceID: previous?.targetApplicationInstanceID,
            presence: previous?.presence ?? .unknown,
            origin: previous == nil ? .unresolved : .preserved,
            hint: previous?.hint,
            previousInstanceID: previous?.targetApplicationInstanceID,
            observation: observation
        )
    }

    static func snapshot(
        targetApplicationID: String,
        instanceID: String?,
        presence: ApplicationPresence,
        origin: ApplicationPresenceOrigin,
        hint: ApplicationPresenceHint?,
        previousInstanceID: String?,
        observation: ApplicationContextObservation
    ) -> ApplicationPresenceSnapshot {
        ApplicationPresenceSnapshot(
            targetApplicationID: targetApplicationID,
            targetApplicationInstanceID: instanceID,
            presence: presence,
            observedSurface: observation.surface,
            origin: origin,
            hint: hint,
            revision: observation.revision,
            observedAtMonotonicNanoseconds: observation.observedAtMonotonicNanoseconds,
            relaunched: previousInstanceID != nil
                && instanceID != nil
                && previousInstanceID != instanceID
                && (presence == .foreground || presence == .visible || presence == .obscured)
        )
    }

    static func hint(from observation: ApplicationContextObservation) -> ApplicationPresenceHint? {
        guard case let .foreground(applicationID, instanceID) = observation.evidence else {
            return nil
        }
        return ApplicationPresenceHint(
            applicationID: applicationID,
            instanceID: instanceID,
            revision: observation.revision,
            observedAtMonotonicNanoseconds: observation.observedAtMonotonicNanoseconds
        )
    }
}

public extension ApplicationPresence {
    /// Whether the application draws a screen Perception can read. A UI tree exists only while
    /// the app renders: in the background or not running, a capture would hand back an empty or
    /// stale tree labelled as the app's screen. `obscured` reads: a system surface over the app
    /// (an alert, a biometric prompt) is exactly what the agent must read to dismiss it.
    /// `unknown` reads too: missing evidence never refuses.
    var drawsReadableScreen: Bool {
        switch self {
        case .background, .notRunning: false
        case .foreground, .visible, .obscured, .unknown: true
        }
    }
}
