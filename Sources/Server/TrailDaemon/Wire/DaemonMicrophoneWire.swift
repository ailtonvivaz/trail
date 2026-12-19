import TrailAPITypes
import TrailTools

extension DaemonWireMapper {
    static func microphoneDriver(
        _ report: DaemonMicrophoneDriverReport
    ) -> Components.Schemas.MicrophoneDriverState {
        let wire: Components.Schemas.MicrophoneDriverState.StatusPayload = switch report.status {
        case .installed: .installed
        case .missing: .missing
        case .outdated: .outdated
        case .notLoaded: .notLoaded
        }
        let simulators = { (list: [DaemonMicrophoneDriverSimulator]) in
            list.map { Components.Schemas.MicrophoneDriverSimulator(deviceId: $0.deviceID.rawValue, name: $0.name) }
        }
        return .init(
            status: wire,
            openSimulators: simulators(report.openSimulators),
            simulatorsWithoutSound: simulators(report.simulatorsWithoutSound)
        )
    }

    static func microphone(_ state: MicrophoneState) -> Components.Schemas.MicrophoneState {
        .init(
            deviceId: state.deviceID,
            supportedSources: state.supportedSources,
            unsupportedReason: state.unsupportedReason,
            source: state.source,
            applicationId: state.applicationID,
            injecting: state.injecting,
            pending: state.pending,
            permission: state.permission,
            history: state.history.map {
                .init(
                    source: $0.source,
                    kind: $0.kind,
                    timestamp: $0.timestamp,
                    duration: $0.duration,
                    text: $0.text,
                    fileName: $0.fileName
                )
            },
            level: state.level,
            selection: state.selection.flatMap(microphoneSelection),
            audioDuration: state.audioDuration,
            inputs: state.inputs.prefix(64).map { .init(id: $0.id, name: $0.name) },
            defaultInput: state.defaultInput
        )
    }

    /// A selection with its app; nil without one (the wire always names the app).
    static func microphoneSelection(_ selection: MicrophoneSelection) -> Components.Schemas.MicrophoneSelection? {
        guard let applicationID = selection.applicationID else { return nil }
        return .init(
            source: selection.source,
            applicationId: applicationID,
            path: selection.path,
            loop: selection.loop,
            text: selection.text,
            voice: selection.voice,
            language: selection.language,
            input: selection.input
        )
    }

    static func microphonePresets(
        _ library: DaemonMicrophonePresetStore.Library
    ) -> Components.Schemas.MicrophonePresetCollection {
        .init(
            applicationId: library.applicationID,
            presets: library.presets.map { preset in
                let selection = preset.selection
                return .init(
                    id: preset.id,
                    name: preset.name,
                    selection: .init(
                        source: selection.source,
                        applicationId: library.applicationID,
                        path: selection.path,
                        loop: selection.loop,
                        text: selection.text,
                        voice: selection.voice,
                        language: selection.language
                    ),
                    pinned: preset.pinned,
                    usedAt: preset.usedAt
                )
            }
        )
    }
}
