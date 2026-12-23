import TrailAPITypes
import TrailRuntime
import TrailTools

extension DaemonWireMapper {
    static func soundOutput(_ state: SoundOutputState) -> Components.Schemas.SoundOutputState {
        .init(
            deviceId: state.deviceID.rawValue,
            unsupportedReason: state.support.unsupported?.rawValue,
            needsDriver: state.support.needsDriver,
            output: state.preference.output ?? SoundOutputPreference.system,
            outputName: state.preference.outputName,
            outputAvailable: state.outputAvailable,
            muted: state.preference.muted,
            muteForAgents: state.preference.muteForAgents,
            silence: state.silence?.rawValue,
            agentUsing: state.agentUsing,
            recentAgent: state.recentAgent,
            played: state.played,
            showsControl: state.showsControl,
            level: state.level,
            outputs: state.outputs.prefix(64).map { .init(id: $0.id, name: $0.name) },
            defaultOutput: state.defaultOutput
        )
    }
}

extension DaemonOpenAPIHandler {
    func getSoundOutput(_ input: Operations.GetSoundOutput.Input) async throws -> Operations.GetSoundOutput.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.SoundOutputRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.soundOutput(deviceID: application.resolveDeviceSelector(wire.deviceId))
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.soundOutput(state))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setSoundOutput(_ input: Operations.SetSoundOutput.Input) async throws -> Operations.SetSoundOutput.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.SoundOutputChangeRequest = switch input.body {
            case let .json(request): request
            }
            let requester = try SoundOutputRequester(
                clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind), clientInstanceID: wire.clientInstanceId
            )
            let state = try await application.changeSoundOutput(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                output: wire.output, muted: wire.muted, muteForAgents: wire.muteForAgents, requester: requester
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.soundOutput(state))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }
}
