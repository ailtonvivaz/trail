import Foundation
import OpenAPIRuntime
import TrailRuntime
import TrailTools
import TrailAPITypes

struct DaemonOpenAPIHandler: APIProtocol {
    typealias ShutdownObserver = @Sendable (Task<DaemonShutdownResult, Never>) async -> Void

    let application: DaemonApplication
    private let correlationGenerator: any DaemonCorrelationIDGenerating
    private let shutdownObserver: ShutdownObserver
    /// Trail Remote's access; nil where the daemon offers none (tests, other hosts).
    let remoteAccess: RemoteAccessService?

    init(
        application: DaemonApplication,
        correlationGenerator: any DaemonCorrelationIDGenerating = UUIDDaemonCorrelationIDGenerator(),
        shutdownObserver: @escaping ShutdownObserver = { _ in },
        remoteAccess: RemoteAccessService? = nil,
    ) {
        self.application = application
        self.correlationGenerator = correlationGenerator
        self.shutdownObserver = shutdownObserver
        self.remoteAccess = remoteAccess
    }

    func getHealth(
        _ input: Operations.GetHealth.Input,
    ) async throws -> Operations.GetHealth.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let snapshot = await application.health()
            guard snapshot.isReady else {
                throw TrailError(
                    code: .daemonUnavailable,
                    message: "The daemon is draining or stopped.",
                    retryable: true,
                )
            }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.health(
                    snapshot,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getHostReadiness(
        _ input: Operations.GetHostReadiness.Input
    ) async throws -> Operations.GetHostReadiness.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let report = try await application.hostReadiness()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.hostReadiness(
                    report,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listDevices(
        _ input: Operations.ListDevices.Input,
    ) async throws -> Operations.ListDevices.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let snapshot = try await application.discoverDevices()
            let screenReaders = try await application.screenReaderStates()
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceList(
                    snapshot,
                    screenReaders: screenReaders,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                    holders: application.deviceHolders(in: snapshot),
                    stopping: application.stoppingDeviceIDs(),
                    usage: await application.deviceUsageProjection()
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startDevice(
        _ input: Operations.StartDevice.Input
    ) async throws -> Operations.StartDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceStartRequest = switch input.body {
            case let .json(request): request
            }
            // Lifecycle selectors name a device in any state; Session-scoped operations keep
            // the started-only scope because they require readiness.
            let deviceID = try await application.resolveDeviceSelector(
                request.deviceId,
                scope: .discovered
            )
            let result = try await application.startDevice(deviceID: deviceID, coldBoot: request.coldBoot ?? false)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceStart(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func stopDevice(
        _ input: Operations.StopDevice.Input
    ) async throws -> Operations.StopDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceStopRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(
                request.deviceId,
                scope: .discovered
            )
            let result = try await application.stopDevice(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceStop(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func restartDevice(
        _ input: Operations.RestartDevice.Input
    ) async throws -> Operations.RestartDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceRestartRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(
                request.deviceId,
                scope: .discovered
            )
            let result = try await application.restartDevice(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceRestart(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func takeOverDevice(
        _ input: Operations.TakeOverDevice.Input
    ) async throws -> Operations.TakeOverDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceTakeOverRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(
                request.deviceId,
                scope: .discovered
            )
            let previous = try await application.takeOverDevice(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceTakeOver(
                    deviceID: deviceID,
                    previousHolder: previous,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func forgetDevice(
        _ input: Operations.ForgetDevice.Input
    ) async throws -> Operations.ForgetDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceForgetRequest = switch input.body {
            case let .json(request): request
            }
            // The one operation that targets a device that is not connected.
            let deviceID = try await application.resolveKnownDeviceSelector(request.deviceId)
            try await application.forgetDevice(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceForget(
                    deviceID: deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func deleteDevice(
        _ input: Operations.DeleteDevice.Input
    ) async throws -> Operations.DeleteDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceDeleteRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(
                request.deviceId,
                scope: .discovered
            )
            try await application.deleteDevice(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceDelete(
                    deviceID: deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func useDevice(
        _ input: Operations.UseDevice.Input
    ) async throws -> Operations.UseDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceUseRequest = switch input.body {
            case let .json(request): request
            }
            // A connected device only: a disconnected one answers `device_not_ready`.
            let deviceID = try await application.resolveDeviceSelector(request.deviceId, scope: .discovered)
            let projection = try await application.useDevice(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceUse(
                    deviceID: deviceID,
                    projection: projection,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func releaseDevice(
        _ input: Operations.ReleaseDevice.Input
    ) async throws -> Operations.ReleaseDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceUseReleaseRequest = switch input.body {
            case let .json(request): request
            }
            // A device that was unplugged while reconnecting must still be releasable.
            let deviceID = try await application.resolveKnownDeviceSelector(request.deviceId)
            let released = try await application.releaseDevice(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceUseRelease(
                    deviceID: deviceID,
                    released: released,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getPhysicalDevicePreferences(
        _ input: Operations.GetPhysicalDevicePreferences.Input
    ) async throws -> Operations.GetPhysicalDevicePreferences.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let preferences = await application.physicalDevicePreferences.current()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.physicalDevicePreferences(
                    preferences,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setPhysicalDevicePreferences(
        _ input: Operations.SetPhysicalDevicePreferences.Input
    ) async throws -> Operations.SetPhysicalDevicePreferences.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PhysicalDevicePreferencesChangeRequest = switch input.body {
            case let .json(request): request
            }
            let preferences = try await application.physicalDevicePreferences.set(
                turnOnWirelessWhenPlugged: request.turnOnWirelessWhenPlugged
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.physicalDevicePreferences(
                    preferences,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listSessions(
        _ input: Operations.ListSessions.Input,
    ) async throws -> Operations.ListSessions.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let snapshots = try await application.sessionSnapshots()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.sessionList(
                    snapshots,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func probeSession(
        _ input: Operations.ProbeSession.Input,
    ) async throws -> Operations.ProbeSession.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SessionProbeRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let owner = try SessionOwnerRequest(
                clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                clientInstanceID: request.clientInstanceId,
                operation: "session.probe",
                correlationID: context.correlationID,
                clientName: DaemonWireRequestContext.clientName
            )
            let result = try await application.probeSession(
                deviceID: deviceID,
                owner: owner,
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.probe(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func presentDevice(
        _ input: Operations.PresentDevice.Input
    ) async throws -> Operations.PresentDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DevicePresentationRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let receipt = try await application.presentDevice(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.devicePresentation(
                    receipt,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getDeviceFold(
        _ input: Operations.GetDeviceFold.Input
    ) async throws -> Operations.GetDeviceFold.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.OutputRequest = switch input.body {
            case let .json(request): request
            }
            let observation = try await application.getDeviceFold(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "device.fold.read",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.deviceFold(
                    observation,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getDeviceDrivers(
        _ input: Operations.GetDeviceDrivers.Input
    ) async throws -> Operations.GetDeviceDrivers.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceDriversRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let snapshot = await application.deviceDrivers.snapshot(for: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceDrivers(
                    snapshot.drivers,
                    controller: snapshot.controller,
                    deviceID: deviceID
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getDeviceControl(
        _ input: Operations.GetDeviceControl.Input
    ) async throws -> Operations.GetDeviceControl.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceControlRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let controller = try await application.deviceControlHolder(for: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceControl(
                    deviceID: deviceID,
                    controller: controller,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func releaseDeviceControl(
        _ input: Operations.ReleaseDeviceControl.Input
    ) async throws -> Operations.ReleaseDeviceControl.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceControlReleaseRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let previous = try await application.releaseDeviceControl(for: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceControlRelease(
                    deviceID: deviceID,
                    previousController: previous,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getProtectedScreen(
        _ input: Operations.GetProtectedScreen.Input
    ) async throws -> Operations.GetProtectedScreen.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.OutputRequest = switch input.body {
            case let .json(request): request
            }
            let observation = try await application.getProtectedScreen(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "device.protected-screen.read",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.protectedScreen(
                    observation,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func changeDeviceFold(
        _ input: Operations.ChangeDeviceFold.Input
    ) async throws -> Operations.ChangeDeviceFold.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceFoldChangeRequest = switch input.body {
            case let .json(request): request
            }
            let change = try DaemonWireMapper.deviceFoldChange(
                request
            )
            let receipt = try await application.changeDeviceFold(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "device.fold.change",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                request: change
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.deviceFoldChange(
                    receipt,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startCapture(_ input: Operations.StartCapture.Input) async throws -> Operations.StartCapture.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureStartRequest = switch input.body {
            case let .json(request): request
            }
            let status = try await application.startCapture(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                kind: request.kind == .video ? .video : .image,
                applicationID: request.applicationId,
                deviceSound: request.deviceSound,
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "capture.\(request.kind.rawValue)",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    capture: try DaemonWireMapper.capture(status),
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func stopCapture(_ input: Operations.StopCapture.Input) async throws -> Operations.StopCapture.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureStopRequest = switch input.body {
            case let .json(request): request
            }
            let status = try await application.stopCapture(captureID: request.captureId)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    capture: try DaemonWireMapper.capture(status),
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func appendCaptureViews(_ input: Operations.AppendCaptureViews.Input) async throws -> Operations.AppendCaptureViews.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureViewsRequest = switch input.body {
            case let .json(request): request
            }
            let views = try request.views.map { view -> DaemonTimedCaptureView in
                guard view.rotation.count == 4, view.rotation.allSatisfy(\.isFinite),
                      view.hingeAngleDegrees.isFinite, view.foldTurnShare.isFinite
                else {
                    throw TrailError(code: .invalidArgument, message: "A 3D view needs a finite angle, share and a 4-value rotation.")
                }
                return DaemonTimedCaptureView(
                    ageNanoseconds: UInt64(max(0, view.ageMilliseconds ?? 0)) * 1_000_000,
                    view: DaemonCaptureView(
                        hingeAngleDegrees: view.hingeAngleDegrees,
                        rotation: view.rotation,
                        foldTurnShare: view.foldTurnShare
                    )
                )
            }
            let accepted = try await application.appendCaptureViews(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                views: views
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    accepted: Int64(accepted),
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func exportCapture(_ input: Operations.ExportCapture.Input) async throws -> Operations.ExportCapture.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureExportRequest = switch input.body {
            case let .json(request): request
            }
            let export = try await application.exportCapture(
                DaemonWireMapper.captureReference(captureID: request.captureId, path: request.path),
                options: DaemonWireMapper.captureExportOptions(request),
                exportID: request.exportId
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    export: try DaemonWireMapper.captureExport(export),
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readCapture(_ input: Operations.ReadCapture.Input) async throws -> Operations.ReadCapture.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureReadRequest = switch input.body {
            case let .json(request): request
            }
            let status = try await application.readCapture(
                DaemonWireMapper.captureReference(captureID: request.captureId, path: request.path)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    capture: try DaemonWireMapper.capture(status),
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func importCapture(_ input: Operations.ImportCapture.Input) async throws -> Operations.ImportCapture.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureImportRequest = switch input.body {
            case let .json(request): request
            }
            guard case let .path(path) = try DaemonWireMapper.captureReference(captureID: nil, path: request.path) else {
                throw TrailError(code: .invalidArgument, message: "A Capture import needs a path.")
            }
            let result = try await application.importCapture(path: path)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    capture: try DaemonWireMapper.capture(result.status),
                    imported: result.imported,
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func deleteCaptures(_ input: Operations.DeleteCaptures.Input) async throws -> Operations.DeleteCaptures.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureDeleteRequest = switch input.body {
            case let .json(request): request
            }
            let deleted = try await application.deleteCaptures(request.captureIds)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    deleted: deleted,
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listCaptures(_ input: Operations.ListCaptures.Input) async throws -> Operations.ListCaptures.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureListRequest = switch input.body {
            case let .json(request): request
            }
            var deviceID: DeviceID?
            if let selector = request.deviceId {
                deviceID = try await application.resolveDeviceSelector(selector)
            }
            let captures = try await application.listCaptures(
                deviceID: deviceID,
                kind: request.kind.map { $0 == .video ? .video : .image }
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    captures: try captures.map(DaemonWireMapper.capture),
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    // MARK: - Crashes

    func listCrashes(_ input: Operations.ListCrashes.Input) async throws -> Operations.ListCrashes.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CrashListRequest = switch input.body {
            case let .json(request): request
            }
            var deviceID: DeviceID?
            if let selector = request.deviceId {
                deviceID = try await resolveCrashDevice(selector)
            }
            let crashes = try await application.listCrashes(DaemonWireMapper.crashFilter(
                deviceID: deviceID,
                applicationID: request.applicationId,
                since: request.since,
                includeSystem: request.includeSystem,
                limit: request.limit ?? 50
            ))
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    crashes: DaemonWireMapper.crashSummaries(crashes),
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readCrash(_ input: Operations.ReadCrash.Input) async throws -> Operations.ReadCrash.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CrashReadRequest = switch input.body {
            case let .json(request): request
            }
            let wait = request.waitMilliseconds.flatMap { $0 > 0 ? Duration.milliseconds($0) : nil }
            let (report, folder) = try await application.readCrash(request.crashId, wait: wait)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    summary: try DaemonWireMapper.crashSummary(report),
                    report: request.detail == .full ? try DaemonWireMapper.crashReport(report) : nil,
                    path: folder.path,
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func exportCrash(_ input: Operations.ExportCrash.Input) async throws -> Operations.ExportCrash.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CrashExportRequest = switch input.body {
            case let .json(request): request
            }
            let export = try await application.exportCrash(request.crashId, directory: request.directory)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    crashId: export.crashID,
                    path: export.folder.path,
                    files: export.files,
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func deleteCrashes(_ input: Operations.DeleteCrashes.Input) async throws -> Operations.DeleteCrashes.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CrashDeleteRequest = switch input.body {
            case let .json(request): request
            }
            guard (request.crashIds == nil) != (request.filter == nil) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A crash deletion takes exactly one of crashIds and filter."
                )
            }
            var deviceID: DeviceID?
            if let selector = request.filter?.deviceId {
                deviceID = try await resolveCrashDevice(selector)
            }
            let deleted = try await application.deleteCrashes(
                ids: request.crashIds,
                filter: DaemonWireMapper.crashFilter(
                    deviceID: deviceID,
                    applicationID: request.filter?.applicationId,
                    since: nil,
                    includeSystem: request.filter?.includeSystem,
                    limit: nil
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    deleted: deleted,
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    // MARK: - Simulator profile

    func getSimulatorProfileCatalog(
        _ input: Operations.GetSimulatorProfileCatalog.Input
    ) async throws -> Operations.GetSimulatorProfileCatalog.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let summary = try await application.simulatorProfile.catalog()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonSimulatorProfileWire.catalog(
                    summary,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getSimulatorProfile(
        _ input: Operations.GetSimulatorProfile.Input
    ) async throws -> Operations.GetSimulatorProfile.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SimulatorProfileReadRequest = switch input.body {
            case let .json(request): request
            }
            var deviceID: DeviceID?
            if let selector = request.deviceId, !selector.isEmpty {
                deviceID = try await application.resolveDeviceSelector(selector, scope: .discovered)
            }
            let report = try await application.simulatorProfile.report(
                deviceID: deviceID,
                bundleID: request.bundleId
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonSimulatorProfileWire.profile(
                    report,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func changeSimulatorProfile(
        _ input: Operations.ChangeSimulatorProfile.Input
    ) async throws -> Operations.ChangeSimulatorProfile.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SimulatorProfileChangeRequest = switch input.body {
            case let .json(request): request
            }
            let controller = application.simulatorProfile
            let operation = request.operation
            let report: DaemonSimulatorProfileReport

            switch operation {
            case .setSlim:
                guard let enabled = request.slimEnabled else {
                    throw TrailError(
                        code: .invalidArgument,
                        message: "Turning slimming on or off needs slimEnabled."
                    )
                }
                var deviceID: DeviceID?
                if let selector = request.deviceId, !selector.isEmpty {
                    deviceID = try await application.resolveDeviceSelector(
                        selector,
                        scope: .discovered
                    )
                }
                report = try await controller.setSlim(enabled: enabled, deviceID: deviceID)
            case .enableFeature, .disableFeature:
                let feature = try DaemonSimulatorProfileWire.requireFeature(
                    request.feature,
                    operation: operation
                )
                let selector = try DaemonSimulatorProfileWire.requireDeviceSelector(
                    request.deviceId,
                    operation: operation
                )
                let deviceID = try await application.resolveDeviceSelector(
                    selector,
                    scope: .discovered
                )
                report = try await controller.setFeature(
                    feature,
                    enabled: operation == .enableFeature,
                    reason: request.reason ?? "user",
                    deviceID: deviceID
                )
            case .slimNow, .restoreStock, .resetDevice:
                let selector = try DaemonSimulatorProfileWire.requireDeviceSelector(
                    request.deviceId,
                    operation: operation
                )
                let deviceID = try await application.resolveDeviceSelector(
                    selector,
                    scope: .discovered
                )
                report = switch operation {
                case .slimNow: try await controller.slimNow(deviceID: deviceID)
                case .restoreStock: try await controller.restoreStock(deviceID: deviceID)
                default: try await controller.resetDevice(deviceID)
                }
            case .clearAppleWidgets, .restoreHomeLayout, .cancelHomeLayoutChange, .enableAll, .disableAll:
                let selector = try DaemonSimulatorProfileWire.requireDeviceSelector(
                    request.deviceId,
                    operation: operation
                )
                let deviceID = try await application.resolveDeviceSelector(
                    selector,
                    scope: .discovered
                )
                switch operation {
                case .clearAppleWidgets, .restoreHomeLayout:
                    report = try await controller.requestHomeLayoutChange(
                        operation == .clearAppleWidgets ? .clearAppleWidgets : .restore,
                        deviceID: deviceID
                    )
                case .cancelHomeLayoutChange:
                    report = try await controller.cancelHomeLayoutChange(deviceID: deviceID)
                default:
                    report = try await controller.setAll(
                        enabled: operation == .enableAll,
                        reason: request.reason ?? "user",
                        deviceID: deviceID
                    )
                }
            }

            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonSimulatorProfileWire.profile(
                    report,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func measureSimulatorProfile(
        _ input: Operations.MeasureSimulatorProfile.Input
    ) async throws -> Operations.MeasureSimulatorProfile.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SimulatorProfileMeasurementRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(
                request.deviceId,
                scope: .discovered
            )
            let measurement = try await application.simulatorProfile.measure(
                deviceID: deviceID,
                topCount: request.topCount ?? 0
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonSimulatorProfileWire.measurement(
                    measurement,
                    deviceID: deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    /// The device a crash query names. A stored crash outlives its device: a canonical id is taken
    /// as is (even for a deleted simulator); otherwise started devices first, so a name or platform
    /// that one booted device answers stays unambiguous, then any known device.
    private func resolveCrashDevice(_ selector: String) async throws -> DeviceID {
        let filter = try DeviceCatalog.sessionDefault(in: selector) ?? selector
        if let canonical = DeviceID(rawValue: filter) { return canonical }
        do {
            return try await application.resolveDeviceSelector(selector)
        } catch let error as TrailError where error.code == .deviceNotFound || error.code == .deviceNotReady {
            return try await application.resolveDeviceSelector(selector, scope: .discovered)
        }
    }

    func changeDeviceOrientation(
        _ input: Operations.ChangeDeviceOrientation.Input
    ) async throws -> Operations.ChangeDeviceOrientation.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceOrientationChangeRequest = switch input.body {
            case let .json(request): request
            }
            let change = try await application.changeDeviceOrientation(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "device.orientation.change",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                orientation: try DaemonWireMapper.heldOrientation(request.orientation)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.deviceOrientationChange(
                    change,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getDeviceRotationLock(
        _ input: Operations.GetDeviceRotationLock.Input
    ) async throws -> Operations.GetDeviceRotationLock.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.OutputRequest = switch input.body {
            case let .json(request): request
            }
            let observation = try await application.getDeviceRotationLock(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "device.rotation-lock.read",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.deviceRotationLock(
                    observation,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setDeviceRotationLock(
        _ input: Operations.SetDeviceRotationLock.Input
    ) async throws -> Operations.SetDeviceRotationLock.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceRotationLockChangeRequest = switch input.body {
            case let .json(request): request
            }
            let observation = try await application.setDeviceRotationLock(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "device.rotation-lock.set",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                automatic: request.automatic
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.deviceRotationLock(
                    observation,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startPhysicalDevicePairing(
        _ input: Operations.StartPhysicalDevicePairing.Input
    ) async throws -> Operations.StartPhysicalDevicePairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PhysicalDevicePairingRequest = switch input.body {
            case let .json(request): request
            }
            let ticket = try await application.startPhysicalDevicePairing(
                DaemonWireMapper.physicalDevicePairingRequest(request)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.physicalDevicePairingTicket(
                    ticket,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getPhysicalDevicePairing(
        _ input: Operations.GetPhysicalDevicePairing.Input
    ) async throws -> Operations.GetPhysicalDevicePairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PhysicalDevicePairingReference = switch input.body {
            case let .json(request): request
            }
            let ticket = try await application.physicalDevicePairingTicket(id: request.id)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.physicalDevicePairingTicket(
                    ticket,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func cancelPhysicalDevicePairing(
        _ input: Operations.CancelPhysicalDevicePairing.Input
    ) async throws -> Operations.CancelPhysicalDevicePairing.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PhysicalDevicePairingReference = switch input.body {
            case let .json(request): request
            }
            let pairing = try await application.cancelPhysicalDevicePairing(id: request.id)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.physicalDevicePairingResponse(
                    pairing,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func connectPhysicalDevice(
        _ input: Operations.ConnectPhysicalDevice.Input
    ) async throws -> Operations.ConnectPhysicalDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PhysicalDeviceConnectionRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.connectPhysicalDevice(
                platform: DaemonWireMapper.devicePlatform(request.platform),
                address: request.address
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.physicalDeviceConnection(
                    deviceID: deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    /// What a disconnection request asks to drop.
    enum PhysicalDeviceDisconnectionTarget: Equatable {
        case address(String)
        case device(String)
    }

    /// Exactly one of `address` or `deviceId`; anything else is `invalid_argument` naming the field.
    static func physicalDeviceDisconnectionTarget(
        _ request: Components.Schemas.PhysicalDeviceDisconnectionRequest
    ) throws -> PhysicalDeviceDisconnectionTarget {
        switch (request.address, request.deviceId) {
        case let (address?, nil): .address(address)
        case let (nil, selector?): .device(selector)
        case (nil, nil), (_?, _?):
            throw TrailError(
                code: .invalidArgument,
                message: "Give exactly one of address or deviceId.",
                details: [.init(key: "field", value: request.address == nil ? "deviceId" : "address")]
            )
        }
    }

    func disconnectPhysicalDevice(
        _ input: Operations.DisconnectPhysicalDevice.Input
    ) async throws -> Operations.DisconnectPhysicalDevice.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PhysicalDeviceDisconnectionRequest = switch input.body {
            case let .json(request): request
            }
            let disconnectedDeviceID: DeviceID?
            switch try Self.physicalDeviceDisconnectionTarget(request) {
            case let .address(address):
                try await application.disconnectPhysicalDevice(
                    platform: DaemonWireMapper.devicePlatform(request.platform),
                    address: address
                )
                disconnectedDeviceID = nil
            case let .device(selector):
                let deviceID = try await application.resolveDeviceSelector(selector, scope: .discovered)
                try await application.disconnectDeviceWireless(deviceID: deviceID)
                disconnectedDeviceID = deviceID
            }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.physicalDeviceConnection(
                    deviceID: disconnectedDeviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func useDeviceOverWifi(
        _ input: Operations.UseDeviceOverWifi.Input
    ) async throws -> Operations.UseDeviceOverWifi.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceWifiConnectionRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId, scope: .discovered)
            try await application.useDeviceOverWifi(deviceID: deviceID)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.physicalDeviceConnection(
                    deviceID: deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func restartADBServer(
        _ input: Operations.RestartADBServer.Input
    ) async throws -> Operations.RestartADBServer.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            try await application.restartADBServer()
            return .noContent(.init(headers: .init(xTrailProtocolVersion: context.protocolText)))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listToolCapabilities(
        _ input: Operations.ListToolCapabilities.Input,
    ) async throws -> Operations.ListToolCapabilities.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolCapabilitiesRequest = switch input.body {
            case let .json(request): request
            }
            let report = try await application.toolCapabilities(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.capabilities",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.toolCapabilities(
                    report,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listApplications(
        _ input: Operations.ListApplications.Input,
    ) async throws -> Operations.ListApplications.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ApplicationContextRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.listApplications(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: applicationOwner(
                    clientKind: request.clientKind,
                    clientInstanceID: request.clientInstanceId,
                    operation: "application.list",
                    correlationID: context.correlationID,
                ),
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.applicationList(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getApplicationContext(
        _ input: Operations.GetApplicationContext.Input
    ) async throws -> Operations.GetApplicationContext.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ApplicationContextRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.applicationContext(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: applicationOwner(
                    clientKind: request.clientKind,
                    clientInstanceID: request.clientInstanceId,
                    operation: "application.context",
                    correlationID: context.correlationID
                )
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.applicationContext(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getApplicationIcon(
        _ input: Operations.GetApplicationIcon.Input
    ) async throws -> Operations.GetApplicationIcon.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ApplicationIconRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.applicationIcon(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                applicationID: request.applicationId,
                revisionHint: request.revisionHint,
                owner: applicationOwner(
                    clientKind: request.clientKind,
                    clientInstanceID: request.clientInstanceId,
                    operation: "application.icon",
                    correlationID: context.correlationID
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.applicationIcon(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getApplicationDetails(
        _ input: Operations.GetApplicationDetails.Input
    ) async throws -> Operations.GetApplicationDetails.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ApplicationDetailsRequest = switch input.body {
            case let .json(request): request
            }
            let details = try await application.applicationDetails(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                applicationID: request.applicationId,
                includeDataSize: request.includeDataSize ?? false,
                owner: applicationOwner(
                    clientKind: request.clientKind,
                    clientInstanceID: request.clientInstanceId,
                    operation: "application.details",
                    correlationID: context.correlationID
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.applicationDetails(
                    details,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func exportApplication(
        _ input: Operations.ExportApplication.Input
    ) async throws -> Operations.ExportApplication.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ApplicationExportRequest = switch input.body {
            case let .json(request): request
            }
            guard request.destination.hasPrefix("/") else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The export destination must be an absolute path.",
                    details: [.init(key: "field", value: "destination")]
                )
            }
            let export = try await application.exportApplication(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                applicationID: request.applicationId,
                destination: URL(fileURLWithPath: request.destination, isDirectory: true),
                owner: applicationOwner(
                    clientKind: request.clientKind,
                    clientInstanceID: request.clientInstanceId,
                    operation: "application.export",
                    correlationID: context.correlationID
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    applicationId: export.applicationID,
                    files: export.files,
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion
                    )
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readApplicationIconAsset(
        _ input: Operations.ReadApplicationIconAsset.Input
    ) async throws -> Operations.ReadApplicationIconAsset.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ApplicationIconAssetRequest = switch input.body {
            case let .json(request): request
            }
            _ = try SessionOwnerRequest(
                clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                clientInstanceID: request.clientInstanceId,
                operation: "application.icon.asset",
                correlationID: context.correlationID,
                clientName: DaemonWireRequestContext.clientName
            )
            // The client sends the selector it was given (a name or short reference); resolve
            // it like the descriptor request did, or the asset of a named device is unreachable.
            let asset = try await application.applicationIconAsset(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                applicationID: request.applicationId,
                revision: request.revision,
                sha256: request.sha256
            )
            let contentType = Operations.ReadApplicationIconAsset.Output.Ok.Headers
                .XTrailAssetContentTypePayload(rawValue: asset.mediaType)
            guard let contentType else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The cached application icon has an unsupported content type."
                )
            }
            let body: Operations.ReadApplicationIconAsset.Output.Ok.Body = switch contentType {
            case .imagePng: .png(HTTPBody(asset.data))
            case .imageJpeg: .jpeg(HTTPBody(asset.data))
            }
            return .ok(.init(
                headers: .init(
                    xTrailProtocolVersion: context.protocolText,
                    xTrailApplicationID: asset.applicationID,
                    xTrailIconRevision: asset.revision,
                    xTrailAssetSHA256: asset.sha256,
                    xTrailAssetContentType: contentType,
                    contentLength: asset.data.count
                ),
                body: body
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listSavedDeepLinks(
        _ input: Operations.ListSavedDeepLinks.Input
    ) async throws -> Operations.ListSavedDeepLinks.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SavedDeepLinkApplicationRequest = switch input.body {
            case let .json(request): request
            }
            let collection = try await application.savedDeepLinks(
                applicationID: request.applicationId
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.savedDeepLinks(
                    collection,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func saveDeepLink(
        _ input: Operations.SaveDeepLink.Input
    ) async throws -> Operations.SaveDeepLink.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SavedDeepLinkSaveRequest = switch input.body {
            case let .json(request): request
            }
            guard let url = URL(string: request.url), url.scheme?.isEmpty == false else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A saved Deep Link requires an absolute URL.",
                    details: [.init(key: "field", value: "url")]
                )
            }
            let collection = try await application.saveDeepLink(
                applicationID: request.applicationId,
                name: request.name,
                url: url
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.savedDeepLinks(
                    collection,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func deleteSavedDeepLink(
        _ input: Operations.DeleteSavedDeepLink.Input
    ) async throws -> Operations.DeleteSavedDeepLink.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SavedDeepLinkDeleteRequest = switch input.body {
            case let .json(request): request
            }
            let deleted = try await application.deleteSavedDeepLink(
                applicationID: request.applicationId,
                linkID: request.linkId
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.savedDeepLinkDeletion(
                    applicationID: request.applicationId,
                    linkID: request.linkId,
                    deleted: deleted,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func performApplicationOperation(
        _ input: Operations.PerformApplicationOperation.Input,
    ) async throws -> Operations.PerformApplicationOperation.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ApplicationOperationRequest = switch input.body {
            case let .json(request): request
            }
            let operation = try applicationOperation(request)
            if request.operation == .clearData {
            }
            let result = try await application.performApplicationOperation(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                operation: operation,
                owner: applicationOwner(
                    clientKind: request.clientKind,
                    clientInstanceID: request.clientInstanceId,
                    operation: "application.\(request.operation.rawValue)",
                    correlationID: context.correlationID,
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.applicationOperation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readLogBackfill(
        _ input: Operations.ReadLogBackfill.Input,
    ) async throws -> Operations.ReadLogBackfill.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wireRequest: Components.Schemas.LogBackfillRequest = switch input.body {
            case let .json(request): request
            }
            let request = try LogBackfillRequest(
                scope: DaemonWireMapper.logBackfillScope(wireRequest.scope),
                applicationID: wireRequest.applicationId,
                limit: wireRequest.limit,
                lookbackSeconds: wireRequest.lookbackSeconds,
                source: wireRequest.source.map(DaemonWireMapper.logSource),
            )
            let result = try await application.readLogBackfill(
                deviceID: application.resolveDeviceSelector(wireRequest.deviceId),
                request: request,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wireRequest.clientKind),
                    clientInstanceID: wireRequest.clientInstanceId,
                    operation: "tools.logs.backfill",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.logBackfill(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    /// Writes the `.logarchive` of an `ios-device` into the requested directory. Any other device answers
    /// `physical_unsupported` from the Toolbox.
    func exportLogArchive(
        _ input: Operations.ExportLogArchive.Input,
    ) async throws -> Operations.ExportLogArchive.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wireRequest: Components.Schemas.LogArchiveExportRequest = switch input.body {
            case let .json(request): request
            }
            let request = try LogArchiveExportRequest(
                lookbackSeconds: wireRequest.lookbackSeconds,
                destinationDirectory: wireRequest.destinationDirectory,
            )
            let result = try await application.exportLogArchive(
                deviceID: application.resolveDeviceSelector(wireRequest.deviceId),
                request: request,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wireRequest.clientKind),
                    clientInstanceID: wireRequest.clientInstanceId,
                    operation: "tools.logs.archive-export",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(.init(
                    path: result.path,
                    bytes: result.bytes,
                    durationMs: result.durationMilliseconds,
                    metadata: DaemonWireMapper.metadata(
                        correlationID: context.correlationID,
                        protocolVersion: context.protocolVersion,
                    ),
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func samplePerformance(
        _ input: Operations.SamplePerformance.Input,
    ) async throws -> Operations.SamplePerformance.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wireRequest: Components.Schemas.PerformanceSampleRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.samplePerformance(
                deviceID: application.resolveDeviceSelector(wireRequest.deviceId),
                request: PerformanceSampleRequest(
                    applicationID: wireRequest.applicationId,
                    processID: wireRequest.processId,
                ),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wireRequest.clientKind),
                    clientInstanceID: wireRequest.clientInstanceId,
                    operation: "tools.performance.sample",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.performanceSample(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setLocation(
        _ input: Operations.SetLocation.Input,
    ) async throws -> Operations.SetLocation.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SetLocationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.setLocation(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                coordinates: LocationCoordinates(
                    latitude: request.latitude,
                    longitude: request.longitude,
                ),
                place: try request.place.map { try tripPlace($0) },
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.location.set",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationMutation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func clearLocation(
        _ input: Operations.ClearLocation.Input,
    ) async throws -> Operations.ClearLocation.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolOperationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.clearLocation(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.location.clear",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationMutation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getCurrentLocation(
        _ input: Operations.GetCurrentLocation.Input
    ) async throws -> Operations.GetCurrentLocation.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolOperationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.currentLocation(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.location.current",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationReadback(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func searchLocationPlaces(
        _ input: Operations.SearchLocationPlaces.Input
    ) async throws -> Operations.SearchLocationPlaces.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.LocationSearchRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID: DeviceID? = if let selector = request.deviceId {
                try await application.resolveDeviceSelector(selector)
            } else {
                nil
            }
            let places = try await application.searchLocationPlaces(
                query: request.query,
                deviceID: deviceID,
                limit: request.limit ?? 5,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.location.search",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationSearch(
                    places,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getLocationPlaces(
        _ input: Operations.GetLocationPlaces.Input
    ) async throws -> Operations.GetLocationPlaces.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let library = try await application.locationPlaces()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationPlaces(
                    library,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func upsertLocationPlace(
        _ input: Operations.UpsertLocationPlace.Input
    ) async throws -> Operations.UpsertLocationPlace.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.LocationPlaceMutationRequest = switch input.body {
            case let .json(request): request
            }
            let library = try await application.upsertLocationPlace(
                try locationPlace(request.value1)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationPlaces(
                    library,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func deleteLocationPlace(
        _ input: Operations.DeleteLocationPlace.Input
    ) async throws -> Operations.DeleteLocationPlace.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.LocationPlaceDeleteRequest = switch input.body {
            case let .json(request): request
            }
            let library = try await application.deleteLocationPlace(id: try uuid(request.id))
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationPlaces(
                    library,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setLocationPlacePinned(
        _ input: Operations.SetLocationPlacePinned.Input
    ) async throws -> Operations.SetLocationPlacePinned.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.LocationPlacePinRequest = switch input.body {
            case let .json(request): request
            }
            let library = try await application.setLocationPlacePinned(
                id: try uuid(request.id),
                pinned: request.pinned
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationPlaces(
                    library,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startLocationTrip(
        _ input: Operations.StartLocationTrip.Input
    ) async throws -> Operations.StartLocationTrip.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.LocationTripStartRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let status = try await application.startLocationTrip(
                deviceID: deviceID,
                destination: try tripDestination(request.destination),
                mode: try travelMode(request.mode),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.location.playback",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationTrip(
                    deviceID: deviceID,
                    status: status,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getLocationTrip(
        _ input: Operations.GetLocationTrip.Input
    ) async throws -> Operations.GetLocationTrip.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolOperationRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let status = try await application.locationTrip(deviceID: deviceID)
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationTrip(
                    deviceID: deviceID,
                    status: status,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func controlLocationTrip(
        _ input: Operations.ControlLocationTrip.Input
    ) async throws -> Operations.ControlLocationTrip.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.LocationTripControlRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let control: DaemonLocationTripControl = switch request.action {
            case .pause: .pause
            case .resume: .resume
            case .configure: try .configure(mode: travelMode(request.mode))
            case .stop: .stop
            }
            let status = try await application.controlLocationTrip(
                deviceID: deviceID,
                control: control
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.locationTrip(
                    deviceID: deviceID,
                    status: status,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listAppPermissions(
        _ input: Operations.ListAppPermissions.Input,
    ) async throws -> Operations.ListAppPermissions.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.AppPermissionsRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let result = try await application.listAppPermissions(
                deviceID: deviceID,
                bundleID: request.bundleId,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.permissions.list",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.appPermissions(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setAppPermission(
        _ input: Operations.SetAppPermission.Input,
    ) async throws -> Operations.SetAppPermission.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SetAppPermissionRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let mutation = try await application.setAppPermission(
                deviceID: deviceID,
                bundleID: request.bundleId,
                kind: DaemonWireMapper.permissionKind(request.kind),
                status: DaemonWireMapper.permissionStatus(request.status),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.permissions.set",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.appPermissions(
                    mutation.permissions,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func resetAppPermissions(
        _ input: Operations.ResetAppPermissions.Input,
    ) async throws -> Operations.ResetAppPermissions.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.AppPermissionsRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let mutation = try await application.resetAppPermissions(
                deviceID: deviceID,
                bundleID: request.bundleId,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.permissions.reset",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.appPermissions(
                    mutation.permissions,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func detectBiometricPrompt(
        _ input: Operations.DetectBiometricPrompt.Input,
    ) async throws -> Operations.DetectBiometricPrompt.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolOperationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.detectBiometricPrompt(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.biometrics.detect-prompt",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.biometricPrompt(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getBiometricEnrollment(
        _ input: Operations.GetBiometricEnrollment.Input,
    ) async throws -> Operations.GetBiometricEnrollment.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolOperationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.getBiometricEnrollment(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.biometrics.get-enrollment",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.biometricEnrollment(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setBiometricEnrollment(
        _ input: Operations.SetBiometricEnrollment.Input,
    ) async throws -> Operations.SetBiometricEnrollment.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.SetBiometricEnrollmentRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.setBiometricEnrollment(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                enrolled: request.enrolled,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.biometrics.set-enrollment",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.biometricEnrollment(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func respondToBiometricPrompt(
        _ input: Operations.RespondToBiometricPrompt.Input,
    ) async throws -> Operations.RespondToBiometricPrompt.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.BiometricMatchRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.respondToBiometricPrompt(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                outcome: DaemonWireMapper.biometricMatchOutcome(request.outcome),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.biometrics.respond",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.biometricMatch(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readClipboard(
        _ input: Operations.ReadClipboard.Input,
    ) async throws -> Operations.ReadClipboard.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolOperationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.readClipboard(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.clipboard.read",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.clipboardRead(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func writeClipboard(
        _ input: Operations.WriteClipboard.Input,
    ) async throws -> Operations.WriteClipboard.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ClipboardWriteRequest = switch input.body {
            case let .json(request): request
            }
            try ClipboardContract.validate(text: request.text)
            let result = try await application.writeClipboard(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                text: request.text,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.clipboard.write",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.clipboardWrite(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    // MARK: Regional

    func readRegionalSettings(
        _ input: Operations.ReadRegionalSettings.Input,
    ) async throws -> Operations.ReadRegionalSettings.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolOperationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.regionalSettings(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.regional.get",
                    correlationID: context.correlationID,
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.regionalSettingsResponse(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func changeRegionalSettings(
        _ input: Operations.ChangeRegionalSettings.Input,
    ) async throws -> Operations.ChangeRegionalSettings.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.RegionalChangeRequest = switch input.body {
            case let .json(request): request
            }
            let changes = try DaemonWireMapper.regionalChanges(request.changes)
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let dryRun = request.dryRun == true
            let owner = try SessionOwnerRequest(
                clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                clientInstanceID: request.clientInstanceId,
                operation: dryRun ? "tools.regional.preview" : "tools.regional.set",
                correlationID: context.correlationID,
            )
            let body: Components.Schemas.RegionalChangeResponse
            if dryRun {
                body = try DaemonWireMapper.regionalPreviewResponse(
                    try await application.previewRegionalChanges(changes, deviceID: deviceID, owner: owner),
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )
            } else {
                body = try DaemonWireMapper.regionalChangeResponse(
                    try await application.applyRegionalChanges(
                        changes,
                        relaunchArguments: request.relaunchArguments ?? [],
                        deviceID: deviceID,
                        owner: owner,
                    ),
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )
            }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(body),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    // MARK: Screen reader

    func screenReaderState(
        _ input: Operations.ScreenReaderState.Input,
    ) async throws -> Operations.ScreenReaderState.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ScreenReaderStateRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.screenReaderState(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                enabled: request.enabled,
                speechRate: request.speechRate,
                captionPanel: request.captionPanel,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: request.captionPanel != nil
                        ? "tools.screenReader.\(ScreenReaderOperation.captionPanelSet)"
                        : request.speechRate != nil
                        ? "tools.screenReader.\(ScreenReaderOperation.speechRateSet)"
                        : request.enabled == nil ? "tools.screenReader.state" : "tools.screenReader.set",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.screenReaderStateResponse(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func screenReaderCommand(
        _ input: Operations.ScreenReaderCommand.Input,
    ) async throws -> Operations.ScreenReaderCommand.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ScreenReaderCommandRequest = switch input.body {
            case let .json(request): request
            }
            let target = try request.moveTo.map(DaemonWireMapper.screenReaderCursorTarget)
            guard (request.command == nil) != (target == nil) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Send exactly one of `command` or `moveTo`.",
                    details: [.init(key: "field", value: "command")],
                )
            }
            let result = try await application.screenReaderCommand(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                command: request.command.map(DaemonWireMapper.screenReaderCommand),
                moveTo: target,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.screenReader.command",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.screenReaderCommandResponse(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func screenReaderRead(
        _ input: Operations.ScreenReaderRead.Input,
    ) async throws -> Operations.ScreenReaderRead.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ScreenReaderReadRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.screenReaderRead(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                read: request.read.rawValue,
                since: request.since.map { ScreenReaderSpeechMark(UInt64(max(0, $0))) },
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.screenReader.read",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.screenReaderReadResponse(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func captureAccessibilityTree(
        _ input: Operations.CaptureAccessibilityTree.Input,
    ) async throws -> Operations.CaptureAccessibilityTree.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.AccessibilityTreeRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.captureAccessibilityTree(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                options: DaemonWireMapper.accessibilityTreeOptions(
                    request
                ),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.accessibility.tree",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.accessibilityTree(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func accessibilityHitTest(
        _ input: Operations.AccessibilityHitTest.Input,
    ) async throws -> Operations.AccessibilityHitTest.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.AccessibilityHitTestRequest = switch input.body {
            case let .json(request): request
            }
            let point = try NormalizedPoint(x: request.point.x, y: request.point.y)
            let result = try await application.accessibilityHitTest(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                point: point,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.accessibility.hit-test",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.accessibilityHitTest(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readAccessibilitySettings(
        _ input: Operations.ReadAccessibilitySettings.Input,
    ) async throws -> Operations.ReadAccessibilitySettings.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.AccessibilitySettingsRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.readAccessibilitySettings(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                mode: DaemonWireMapper.accessibilitySettingsReadMode(request.mode),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.accessibility.settings.read",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.accessibilitySettings(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func applyAccessibilitySetting(
        _ input: Operations.ApplyAccessibilitySetting.Input,
    ) async throws -> Operations.ApplyAccessibilitySetting.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.AccessibilitySettingMutationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.applyAccessibilitySetting(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                key: DaemonWireMapper.accessibilitySettingKey(request.key),
                value: request.value,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.accessibility.settings.set",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.accessibilitySettingMutation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func restartAccessibilityService(
        _ input: Operations.RestartAccessibilityService.Input,
    ) async throws -> Operations.RestartAccessibilityService.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.AccessibilityServiceRestartRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.restartAccessibilityService(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.accessibility.service.restart",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.accessibilityServiceRestart(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func restoreAccessibilitySettings(
        _ input: Operations.RestoreAccessibilitySettings.Input,
    ) async throws -> Operations.RestoreAccessibilitySettings.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.AccessibilitySettingsRestoreRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.restoreAccessibilitySettings(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                settings: request.settings.map(DaemonWireMapper.accessibilitySettingState),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "tools.accessibility.settings.restore",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.accessibilitySettings(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listAppDataSources(
        _ input: Operations.ListAppDataSources.Input,
    ) async throws -> Operations.ListAppDataSources.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.AppDataSourcesRequest = switch input.body {
            case let .json(value): value
            }
            let result = try await application.listAppDataSources(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                request: AppDataListSourcesRequest(applicationID: wire.applicationId),
                owner: appDataOwner(wire.clientKind, wire.clientInstanceId, "listSources", context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.appDataSources(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func configureNetworkProxy(
        _ input: Operations.ConfigureNetworkProxy.Input,
    ) async throws -> Operations.ConfigureNetworkProxy.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.NetworkProxyConfigurationRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.configureNetworkProxy(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                request: NetworkProxyConfiguration(
                    host: wire.host,
                    port: wire.port,
                    caCertificatePath: wire.caCertificatePath,
                    trafficID: wire.trafficId,
                    applicationID: wire.applicationId,
                ),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.network.configure",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkConfiguration(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readAppDataContent(
        _ input: Operations.ReadAppDataContent.Input,
    ) async throws -> Operations.ReadAppDataContent.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.AppDataContentRequest = switch input.body {
            case let .json(value): value
            }
            let result = try await application.readAppDataContent(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                request: AppDataReadContentRequest(
                    applicationID: wire.applicationId,
                    sourceID: wire.sourceId,
                ),
                owner: appDataOwner(wire.clientKind, wire.clientInstanceId, "readContent", context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.appDataContent(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func clearNetworkProxy(
        _ input: Operations.ClearNetworkProxy.Input,
    ) async throws -> Operations.ClearNetworkProxy.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.NetworkProxyClearRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.clearNetworkProxy(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.network.clear",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkClear(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readAppDataTable(
        _ input: Operations.ReadAppDataTable.Input,
    ) async throws -> Operations.ReadAppDataTable.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.AppDataTableRequest = switch input.body {
            case let .json(value): value
            }
            let result = try await application.readAppDataTable(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                request: AppDataReadTableRequest(
                    applicationID: wire.applicationId,
                    sourceID: wire.sourceId,
                    table: wire.table,
                    offset: wire.offset,
                    limit: wire.limit,
                    includeInternal: wire.includeInternal,
                ),
                owner: appDataOwner(wire.clientKind, wire.clientInstanceId, "readTable", context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.appDataTablePage(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func probeNetworkProxy(
        _ input: Operations.ProbeNetworkProxy.Input,
    ) async throws -> Operations.ProbeNetworkProxy.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.NetworkProxyProbeRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.probeNetworkProxy(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                request: TrailTools.NetworkProxyProbeRequest(
                    trafficID: wire.trafficId,
                    applicationID: wire.applicationId,
                ),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.network.probe",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkProbe(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startNetworkTraffic(
        _ input: Operations.StartNetworkTraffic.Input,
    ) async throws -> Operations.StartNetworkTraffic.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.NetworkTrafficStartRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.startNetworkTraffic(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                request: NetworkTrafficStartRequest(
                    applicationID: wire.applicationId,
                    trafficID: wire.trafficId,
                ),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.network.capture",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkTrafficState(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getNetworkTrafficState(
        _ input: Operations.GetNetworkTrafficState.Input,
    ) async throws -> Operations.GetNetworkTrafficState.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.NetworkTrafficDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.networkTrafficState(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkTrafficState(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getReactNativeStatus(
        _ input: Operations.GetReactNativeStatus.Input,
    ) async throws -> Operations.GetReactNativeStatus.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.ReactNativeStatusRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(wire.deviceId)
            let status = try await application.reactNativeStatus(
                deviceID: deviceID,
                applicationID: wire.applicationId,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.reactNative.status",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.reactNativeStatus(
                    status,
                    deviceID: deviceID,
                    applicationID: wire.applicationId,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func reconnectReactNative(
        _ input: Operations.ReconnectReactNative.Input,
    ) async throws -> Operations.ReconnectReactNative.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.ReactNativeStatusRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(wire.deviceId)
            let status = try await application.reconnectReactNative(
                deviceID: deviceID,
                applicationID: wire.applicationId,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.reactNative.reconnect",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.reactNativeStatus(
                    status,
                    deviceID: deviceID,
                    applicationID: wire.applicationId,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func stopNetworkTraffic(
        _ input: Operations.StopNetworkTraffic.Input,
    ) async throws -> Operations.StopNetworkTraffic.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.NetworkTrafficDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.stopNetworkTraffic(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkTrafficState(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readNetworkBody(
        _ input: Operations.ReadNetworkBody.Input
    ) async throws -> Operations.ReadNetworkBody.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.NetworkBodyReadRequest = switch input.body {
            case let .json(request): request
            }
            let reference = try TrailTools.NetworkBodyReference(
                sha256: request.reference.sha256,
                byteCount: request.reference.byteCount,
                capturedCount: request.reference.capturedCount,
                mediaType: request.reference.mediaType,
                charset: request.reference.charset,
                contentEncoding: request.reference.contentEncoding,
                filename: request.reference.filename,
                truncated: request.reference.truncated
            )
            let data = try await application.readNetworkBody(
                trafficID: request.trafficId,
                reference: reference
            )
            return .ok(.init(
                headers: .init(
                    xTrailProtocolVersion: context.protocolText,
                    xTrailTrafficID: request.trafficId,
                    xTrailBodySHA256: reference.sha256,
                    xTrailBodyByteCount: data.count
                ),
                body: .binary(HTTPBody(data))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func exportNetworkHAR(
        _ input: Operations.ExportNetworkHAR.Input
    ) async throws -> Operations.ExportNetworkHAR.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.NetworkTrafficArtifactRequest = switch input.body {
            case let .json(request): request
            }
            let data = try await application.exportNetworkHAR(trafficID: request.trafficId)
            guard let json = String(data: data, encoding: .utf8) else {
                throw TrailError(
                    code: .internal,
                    message: "The generated Network HAR was not valid UTF-8."
                )
            }
            return .ok(.init(
                headers: .init(
                    xTrailProtocolVersion: context.protocolText,
                    xTrailTrafficID: request.trafficId
                ),
                body: .json(json)
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readNetworkEventBackfill(
        _ input: Operations.ReadNetworkEventBackfill.Input
    ) async throws -> Operations.ReadNetworkEventBackfill.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.NetworkEventBackfillRequest = switch input.body {
            case let .json(request): request
            }
            let events = try await application.readNetworkEventBackfill(
                trafficID: request.trafficId,
                limit: request.limit
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkEventBackfill(
                    trafficID: request.trafficId,
                    events: events,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func applyNetworkCondition(
        _ input: Operations.ApplyNetworkCondition.Input
    ) async throws -> Operations.ApplyNetworkCondition.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.NetworkConditionApplyRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.applyNetworkCondition(
                trafficID: request.trafficId,
                condition: try networkCondition(request.condition)
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkConditionState(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getNetworkConditionState(
        _ input: Operations.GetNetworkConditionState.Input
    ) async throws -> Operations.GetNetworkConditionState.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.NetworkTrafficArtifactRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.networkConditionState(trafficID: request.trafficId)
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkConditionState(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func clearNetworkCondition(
        _ input: Operations.ClearNetworkCondition.Input
    ) async throws -> Operations.ClearNetworkCondition.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.NetworkTrafficArtifactRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.clearNetworkCondition(trafficID: request.trafficId)
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkConditionState(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func reconcileNetworkCondition(
        _ input: Operations.ReconcileNetworkCondition.Input
    ) async throws -> Operations.ReconcileNetworkCondition.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.NetworkTrafficArtifactRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.reconcileNetworkCondition(trafficID: request.trafficId)
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.networkConditionState(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func queryNetworkFlows(
        _ input: Operations.QueryNetworkFlows.Input
    ) async throws -> Operations.QueryNetworkFlows.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.NetworkFlowQueryRequest = switch input.body {
            case let .json(request): request
            }
            let filter = try NetworkFlowFilter(
                host: wire.host,
                method: wire.method,
                status: wire.status,
                route: wire.route
            )
            if wire.deviceId == nil || !filter.isEmpty {
            }
            let deviceID: DeviceID
            if let selector = wire.deviceId {
                deviceID = try await application.resolveDeviceSelector(selector)
            } else {
                deviceID = try await application.networkEventBroker.deviceID(
                    owningTraffic: wire.trafficId
                )
            }
            let limit = wire.limit ?? 20
            guard (1 ... 100).contains(limit),
                  (wire.operation == .list) == (wire.flowId == nil),
                  wire.operation == .list || filter.isEmpty
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Network flow query arguments do not match the selected operation."
                )
            }
            let retained = try await application.networkEventBroker.retained(
                deviceID: deviceID,
                trafficID: wire.trafficId
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.networkFlowQueryResponse(
                    deviceID: deviceID,
                    trafficID: wire.trafficId,
                    operation: wire.operation,
                    flowID: wire.flowId,
                    limit: limit,
                    filter: filter,
                    retained: retained,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listMicrophonePresets(
        _ input: Operations.ListMicrophonePresets.Input
    ) async throws -> Operations.ListMicrophonePresets.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.MicrophonePresetApplicationRequest = switch input.body {
            case let .json(request): request
            }
            let library = try await application.microphonePresets(applicationID: request.applicationId)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.microphonePresets(library))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func saveMicrophonePreset(
        _ input: Operations.SaveMicrophonePreset.Input
    ) async throws -> Operations.SaveMicrophonePreset.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.MicrophonePreset = switch input.body {
            case let .json(request): request
            }
            let selection = request.selection
            let library = try await application.saveMicrophonePreset(
                id: request.id,
                name: request.name,
                selection: .init(
                    source: selection.source,
                    applicationID: selection.applicationId,
                    path: selection.path,
                    loop: selection.loop,
                    text: selection.text,
                    voice: selection.voice,
                    language: selection.language
                ),
                pinned: request.pinned ?? true
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.microphonePresets(library))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func deleteMicrophonePreset(
        _ input: Operations.DeleteMicrophonePreset.Input
    ) async throws -> Operations.DeleteMicrophonePreset.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.MicrophonePresetDeleteRequest = switch input.body {
            case let .json(request): request
            }
            let library = try await application.deleteMicrophonePreset(
                applicationID: request.applicationId, id: request.id
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.microphonePresets(library))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getMicrophone(
        _ input: Operations.GetMicrophone.Input
    ) async throws -> Operations.GetMicrophone.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.MicrophoneDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.microphone(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.microphone.get",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.microphone(state))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setMicrophone(
        _ input: Operations.SetMicrophone.Input
    ) async throws -> Operations.SetMicrophone.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.MicrophoneSetSourceRequest = switch input.body {
            case let .json(request): request
            }
            let state = try await application.setMicrophone(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                selection: MicrophoneSelection(
                    source: wire.source,
                    applicationID: wire.applicationId,
                    path: wire.path,
                    loop: wire.loop,
                    text: wire.text,
                    voice: wire.voice,
                    language: wire.language,
                    input: wire.input
                ),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.microphone.set",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.microphone(state))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getMicrophoneDriver(
        _ input: Operations.GetMicrophoneDriver.Input
    ) async throws -> Operations.GetMicrophoneDriver.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let status = try await application.microphoneDriverStatus()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.microphoneDriver(status))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func changeMicrophoneDriver(
        _ input: Operations.ChangeMicrophoneDriver.Input
    ) async throws -> Operations.ChangeMicrophoneDriver.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.MicrophoneDriverChangeRequest = switch input.body {
            case let .json(request): request
            }
            let action: DaemonMicrophoneDriverAction = switch wire.action {
            case .install: .install
            case .remove: .remove
            }
            let status = try await application.changeMicrophoneDriver(
                action, restartSimulators: wire.restartSimulators ?? false,
                confirmedSimulatorIDs: wire.confirmedSimulatorIds
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.microphoneDriver(status))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func describeCamera(
        _ input: Operations.DescribeCamera.Input,
    ) async throws -> Operations.DescribeCamera.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(wire.deviceId)
            let result = try await application.describeCamera(
                deviceID: deviceID,
                owner: cameraOwner(wire, operation: "tools.camera.describe", context: context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.cameraDescription(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setCameraSource(
        _ input: Operations.SetCameraSource.Input,
    ) async throws -> Operations.SetCameraSource.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraSetSourceRequest = switch input.body {
            case let .json(request): request
            }
            let sourceKind: TrailTools.CameraSourceKind = switch wire.source.kind {
            case .image: .image
            case .video: .video
            case .webcam: .webcam
            }
            let sourceFit: TrailTools.CameraSourceFit = switch wire.source.fit {
            case .contain: .contain
            case .cover: .cover
            }
            let source = try TrailTools.CameraSource(
                kind: sourceKind,
                path: wire.source.path,
                webcamID: wire.source.webcamId,
                fit: sourceFit,
                mirror: wire.source.mirror,
            )
            let selection = try CameraSourceSelection(
                source: source,
                applicationID: wire.applicationId,
            )
            let result = try await application.setCameraSource(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                selection: selection,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.camera.set",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.cameraMutation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func confirmCameraActive(
        _ input: Operations.ConfirmCameraActive.Input,
    ) async throws -> Operations.ConfirmCameraActive.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.confirmCameraActive(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: cameraOwner(wire, operation: "tools.camera.confirm", context: context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.cameraActivationConfirmation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func clearCamera(
        _ input: Operations.ClearCamera.Input,
    ) async throws -> Operations.ClearCamera.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.clearCamera(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: cameraOwner(wire, operation: "tools.camera.clear", context: context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.cameraMutation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getCameraRuntimeHealth(
        _ input: Operations.GetCameraRuntimeHealth.Input,
    ) async throws -> Operations.GetCameraRuntimeHealth.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.cameraRuntimeHealth(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: cameraOwner(wire, operation: "tools.camera.health", context: context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.cameraRuntimeHealth(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func restartCameraRuntime(
        _ input: Operations.RestartCameraRuntime.Input,
    ) async throws -> Operations.RestartCameraRuntime.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.restartCameraRuntime(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: cameraOwner(wire, operation: "tools.camera.restart", context: context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.cameraMutation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func releaseCameraRuntime(
        _ input: Operations.ReleaseCameraRuntime.Input,
    ) async throws -> Operations.ReleaseCameraRuntime.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.releaseCameraRuntime(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: cameraOwner(wire, operation: "tools.camera.release", context: context),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.cameraMutation(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func captureCameraPreview(
        _ input: Operations.CaptureCameraPreview.Input,
    ) async throws -> Operations.CaptureCameraPreview.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraPreviewRequest = switch input.body {
            case let .json(request): request
            }
            guard let format = CameraPreviewFormat(rawValue: wire.format.rawValue) else {
                throw TrailError(code: .invalidArgument, message: "Camera preview format is invalid.")
            }
            let deviceID = try await application.resolveDeviceSelector(wire.deviceId)
            let result = try await application.captureCameraPreview(
                deviceID: deviceID,
                request: CameraPreviewRequest(maxWidth: wire.maxWidth, format: format),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
                    clientInstanceID: wire.clientInstanceId,
                    operation: "tools.camera.preview",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            guard let frame = result.frame else {
                return try .noContent(.init(headers: DaemonWireMapper.cameraPreviewNoContentHeaders(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )))
            }
            let body: Operations.CaptureCameraPreview.Output.Ok.Body = switch frame.format {
            case .png: .png(HTTPBody(frame.data))
            case .jpeg: .jpeg(HTTPBody(frame.data))
            }
            return try .ok(.init(
                headers: DaemonWireMapper.cameraPreviewHeaders(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                ),
                body: body,
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readCameraCodes(
        _ input: Operations.ReadCameraCodes.Input,
    ) async throws -> Operations.ReadCameraCodes.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.readCameraCodes(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: cameraOwner(wire, operation: "tools.camera.codes", context: context),
            )
            return try .ok(.init(
                headers: .init(
                    xTrailProtocolVersion: context.protocolText,
                    cacheControl: .noStore,
                ),
                body: .json(DaemonWireMapper.cameraCodes(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func listHostCameras(
        _ input: Operations.ListHostCameras.Input
    ) async throws -> Operations.ListHostCameras.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wire: Components.Schemas.CameraDeviceRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.listHostCameras(
                deviceID: application.resolveDeviceSelector(wire.deviceId),
                owner: cameraOwner(wire, operation: "tools.camera.host-catalog", context: context)
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.hostCameraCatalog(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getScreenInfo(
        _ input: Operations.GetScreenInfo.Input,
    ) async throws -> Operations.GetScreenInfo.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.OutputRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.getScreenInfo(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "screen.info",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.screenInfo(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input,
    ) async throws -> Operations.CaptureScreenImage.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.OutputRequest = switch input.body {
            case let .json(request): request
            }
            let capture = try await application.captureScreenshot(
                deviceID: application.resolveDeviceSelector(request.deviceId),
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "screen.image",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
            )
            return try .ok(.init(
                headers: DaemonWireMapper.screenshotHeaders(
                    capture,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                ),
                body: .png(HTTPBody(capture.png)),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func diagnoseDeviceFrame(
        _ input: Operations.DiagnoseDeviceFrame.Input
    ) async throws -> Operations.DiagnoseDeviceFrame.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.OutputRequest = switch input.body {
            case let .json(request): request
            }
            let diagnosis = try await application.diagnoseDeviceFrame(
                deviceID: try await application.resolveDeviceSelector(request.deviceId, scope: .discovered)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceShellFrameDiagnosisResponse(
                    diagnosis,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func repairDeviceFrame(
        _ input: Operations.RepairDeviceFrame.Input
    ) async throws -> Operations.RepairDeviceFrame.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceShellFrameRepairRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.repairDeviceFrame(
                deviceID: try await application.resolveDeviceSelector(request.deviceId, scope: .discovered),
                confirmed: request.confirm ?? false
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.deviceShellFrameRepairResponse(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func resolveDeviceFrame(
        _ input: Operations.ResolveDeviceFrame.Input
    ) async throws -> Operations.ResolveDeviceFrame.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.OutputRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.resolveDeviceFrame(
                // A stopped device has its shell too (`resolveShellFrame`): a device never started
                // must not be left without one.
                deviceID: try await application.resolveDeviceSelector(
                    request.deviceId,
                    scope: .discovered
                ),
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "device-frame.resolve",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.deviceFrame(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readDeviceFrameAsset(
        _ input: Operations.ReadDeviceFrameAsset.Input
    ) async throws -> Operations.ReadDeviceFrameAsset.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceFrameAssetRequest = switch input.body {
            case let .json(request): request
            }
            // Validate caller identity without acquiring a Session. Asset reads are explicitly
            // cache-only and must not revive a stopped device or invoke a platform provider.
            _ = try SessionOwnerRequest(
                clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                clientInstanceID: request.clientInstanceId,
                operation: "device-frame.asset",
                correlationID: context.correlationID,
                clientName: DaemonWireRequestContext.clientName
            )
            let asset = try await application.readDeviceFrameAsset(
                deviceID: try DeviceID(validating: request.deviceId),
                revision: request.revision,
                sha256: request.sha256
            )
            let body: Operations.ReadDeviceFrameAsset.Output.Ok.Body = switch asset.contentType {
            case "image/png": .png(HTTPBody(asset.data))
            case "image/jpeg": .jpeg(HTTPBody(asset.data))
            case "image/webp": .imageWebp(HTTPBody(asset.data))
            case "image/svg+xml": .imageSvgXml(HTTPBody(asset.data))
            case "image/avif": .imageAvif(HTTPBody(asset.data))
            default:
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The cached device frame asset has an unsupported content type."
                )
            }
            return .ok(.init(
                headers: try DaemonWireMapper.deviceFrameAssetHeaders(
                    asset,
                    protocolVersion: context.protocolVersion
                ),
                body: body
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func resolveDeviceModel(
        _ input: Operations.ResolveDeviceModel.Input
    ) async throws -> Operations.ResolveDeviceModel.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.OutputRequest = switch input.body {
            case let .json(request): request
            }
            let result = try await application.resolveDeviceModel(
                deviceID: try await application.resolveDeviceSelector(request.deviceId),
                owner: try SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "device-model.resolve",
                    correlationID: context.correlationID
                )
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonWireMapper.deviceModel(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readDeviceModelAsset(
        _ input: Operations.ReadDeviceModelAsset.Input
    ) async throws -> Operations.ReadDeviceModelAsset.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.DeviceModelAssetRequest = switch input.body {
            case let .json(request): request
            }
            // Validate caller identity without acquiring a Session: a chunk read only touches the
            // file the store resolved and never revives a device or calls a provider.
            _ = try SessionOwnerRequest(
                clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                clientInstanceID: request.clientInstanceId,
                operation: "device-model.asset",
                correlationID: context.correlationID
            )
            guard let offset = Int(exactly: request.offset) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The device model chunk offset is out of range."
                )
            }
            let chunk = try await application.readDeviceModelChunk(
                deviceID: try DeviceID(validating: request.deviceId),
                sha256: request.sha256,
                offset: offset,
                length: request.length
            )
            return .ok(.init(
                headers: DaemonWireMapper.deviceModelChunkHeaders(
                    chunk,
                    protocolVersion: context.protocolVersion
                ),
                body: .binary(HTTPBody(chunk.data))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input,
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PerceptionSnapshotRequest = switch input.body {
            case let .json(request): request
            }
            let started = DispatchTime.now().uptimeNanoseconds
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let reader = AgentScreenReferences.Reader(
                deviceID: deviceID, kind: try DaemonWireMapper.sessionClientKind(request.clientKind), instanceID: request.clientInstanceId
            )
            let canonical = try await application.capturePerceptionSnapshot(
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: reader.kind,
                    clientInstanceID: reader.instanceID,
                    operation: "perception.snapshot",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                request: request.applicationId.map(PerceptionRequest.init(applicationID:)),
            )
            let captured = DispatchTime.now().uptimeNanoseconds
            let result = switch request.projection ?? .canonical {
            case .canonical:
                canonical
            case .agent:
                AgentPerceptionProjector(layers: Set((request.include ?? []).compactMap {
                    PerceptionLayer(rawValue: $0.rawValue)
                })).project(canonical)
            }
            let projected = DispatchTime.now().uptimeNanoseconds
            if request.projection == .agent {
                AgentScreenReferences.shared.record(result, for: reader)
            }
            let body = try DaemonWireMapper.perceptionSnapshot(
                result,
                correlationID: context.correlationID,
                protocolVersion: context.protocolVersion,
            )
            let mapped = DispatchTime.now().uptimeNanoseconds
            // Daemon side of a snapshot: the Runtime capture, the agent projection and the wire
            // mapping. JSON encoding and transport come after this line.
            let projection: Components.Schemas.PerceptionProjection = request.projection ?? .canonical
            DaemonPerceptionLog.logger.debug(
                "snapshot request: projection=\(projection, privacy: .public) elements=\(result.elements.count, privacy: .public) runtimeUs=\((captured - started) / 1_000, privacy: .public) projectUs=\((projected - captured) / 1_000, privacy: .public) wireUs=\((mapped - projected) / 1_000, privacy: .public)"
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(body),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func scrollUntil(
        _ input: Operations.ScrollUntil.Input,
    ) async throws -> Operations.ScrollUntil.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            // `until` is the element wait's condition.
            let wireRequest: Components.Schemas.ScrollRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(wireRequest.deviceId)
            let reader = AgentScreenReferences.Reader(
                deviceID: deviceID, kind: try DaemonWireMapper.sessionClientKind(wireRequest.clientKind), instanceID: wireRequest.clientInstanceId
            )
            let result = try await application.scroll(
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: reader.kind,
                    clientInstanceID: reader.instanceID,
                    operation: "scroll",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                request: AgentScreenReferences.$reader.withValue(reader) {
                    try DaemonWireMapper.scrollRequest(wireRequest)
                },
            )
            if wireRequest.perceptionProjection == .agent, let screen = result.terminalSnapshot {
                AgentScreenReferences.shared.record(AgentPerceptionProjector().project(screen), for: reader)
            }
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.scrollResponse(
                    result,
                    deviceID: deviceID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                    perceptionProjection: wireRequest.perceptionProjection ?? .canonical,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input,
    ) async throws -> Operations.PerformInputAction.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wireRequest: Components.Schemas.InputActionRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(wireRequest.deviceId)
            let reader = AgentScreenReferences.Reader(
                deviceID: deviceID, kind: try DaemonWireMapper.sessionClientKind(wireRequest.clientKind), instanceID: wireRequest.clientInstanceId
            )
            let request = try AgentScreenReferences.$reader.withValue(reader) {
                try DaemonWireMapper.inputActionRequest(wireRequest)
            }
            let receipt = try await application.performInput(
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: reader.kind,
                    clientInstanceID: reader.instanceID,
                    operation: "input.\(request.action.summary.kind.rawValue)",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                request: request,
            )
            if wireRequest.perceptionProjection == .agent, let screen = receipt.synchronization?.snapshotAfterSettling {
                AgentScreenReferences.shared.record(AgentPerceptionProjector().project(screen), for: reader)
            }
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.inputActionResponse(
                    receipt,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                    perceptionProjection: wireRequest.perceptionProjection ?? .canonical,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input,
    ) async throws -> Operations.WaitForSynchronization.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let wireRequest: Components.Schemas.SynchronizationWaitRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(wireRequest.deviceId)
            let reader = AgentScreenReferences.Reader(
                deviceID: deviceID, kind: try DaemonWireMapper.sessionClientKind(wireRequest.clientKind), instanceID: wireRequest.clientInstanceId
            )
            let request = try AgentScreenReferences.$reader.withValue(reader) {
                try DaemonWireMapper.synchronizationWaitRequest(wireRequest)
            }
            let result = try await application.waitForSynchronization(
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: reader.kind,
                    clientInstanceID: reader.instanceID,
                    operation: "synchronization.\(request.policy.mode.rawValue)",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                request: request,
            )
            if wireRequest.perceptionProjection == .agent, let screen = result.snapshotAfterSettling {
                AgentScreenReferences.shared.record(AgentPerceptionProjector().project(screen), for: reader)
            }
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.synchronizationWaitResponse(
                    result,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                    perceptionProjection: wireRequest.perceptionProjection ?? .canonical,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    // MARK: Scenario

    func validateScenario(
        _ input: Operations.ValidateScenario.Input,
    ) async throws -> Operations.ValidateScenario.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ScenarioValidationRequest = switch input.body {
            case let .json(request): request
            }
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonScenarioWire.validation(
                    application.validateScenario(source: request.source),
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startScenarioRun(
        _ input: Operations.StartScenarioRun.Input,
    ) async throws -> Operations.StartScenarioRun.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ScenarioRunStartRequest = switch input.body {
            case let .json(request): request
            }
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let result = try await application.startScenarioRun(
                deviceID: deviceID,
                owner: SessionOwnerRequest(
                    clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                    clientInstanceID: request.clientInstanceId,
                    operation: "scenario.run",
                    correlationID: context.correlationID,
                    clientName: DaemonWireRequestContext.clientName
                ),
                source: request.source,
                fileName: request.fileName,
                environment: request.env.additionalProperties,
                client: .init(deviceID: deviceID.rawValue, kind: request.clientKind, instanceID: request.clientInstanceId)
            )
            let metadata = DaemonWireMapper.metadata(
                correlationID: context.correlationID,
                protocolVersion: context.protocolVersion
            )
            var body = Components.Schemas.ScenarioRunStartResponse(diagnostics: [], metadata: metadata)
            switch result {
            case let .success(run):
                body.run = try DaemonScenarioWire.run(run)
                body.runDirectory = await application.scenarioRunDirectory(runID: run.id).path
            case let .failure(failure):
                body.diagnostics = DaemonScenarioWire.diagnostics(failure)
            }
            return .ok(.init(headers: .init(xTrailProtocolVersion: context.protocolText), body: .json(body)))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func readScenarioRun(
        _ input: Operations.ReadScenarioRun.Input,
    ) async throws -> Operations.ReadScenarioRun.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ScenarioRunQueryRequest = switch input.body {
            case let .json(request): request
            }
            let run = try await application.readScenarioRun(try await scenarioRunSelector(request))
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonScenarioWire.runResponse(
                    run,
                    directory: await application.scenarioRunDirectory(runID: run.id),
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func cancelScenarioRun(
        _ input: Operations.CancelScenarioRun.Input,
    ) async throws -> Operations.CancelScenarioRun.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ScenarioRunQueryRequest = switch input.body {
            case let .json(request): request
            }
            let run = try await application.cancelScenarioRun(try await scenarioRunSelector(request))
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(try DaemonScenarioWire.runResponse(
                    run,
                    directory: DaemonRemoteRequest.caller == nil ? await application.scenarioRunDirectory(runID: run.id) : nil,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    private func scenarioRunSelector(
        _ request: Components.Schemas.ScenarioRunQueryRequest
    ) async throws -> ScenarioRunSelector {
        // A paired device acts on the device it mirrors: by its id, a Run of any time would answer.
        if DaemonRemoteRequest.caller != nil, request.runId != nil {
            throw TrailError(
                code: .forbidden,
                message: "The request is not allowed.",
                details: [.init(key: "reason", value: "remote_run_id_forbidden")]
            )
        }
        switch (request.runId, request.deviceId) {
        case let (runID?, nil):
            return .run(runID)
        case let (nil, deviceID?):
            return .device(try await application.resolveDeviceSelector(deviceID))
        default:
            throw TrailError(code: .invalidArgument, message: "Name the Run by runId or by deviceId, exactly one.")
        }
    }

    func getScenarioSchema(
        _ input: Operations.GetScenarioSchema.Input,
    ) async throws -> Operations.GetScenarioSchema.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            return try .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonScenarioWire.schema())
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getQuitSettings(
        _ input: Operations.GetQuitSettings.Input,
    ) async throws -> Operations.GetQuitSettings.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let settings = await application.quitSettings.settings()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonQuitSettingsWire.response(
                    settings,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func changeQuitSettings(
        _ input: Operations.ChangeQuitSettings.Input,
    ) async throws -> Operations.ChangeQuitSettings.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.QuitSettingsChangeRequest = switch input.body {
            case let .json(request): request
            }
            let settings = try await application.quitSettings.change(
                keepInMenuBar: request.keepInMenuBar,
                devicesOnQuit: request.devicesOnQuit.map(DaemonQuitSettingsWire.policy)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonQuitSettingsWire.response(
                    settings,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getCaptureSettings(
        _ input: Operations.GetCaptureSettings.Input,
    ) async throws -> Operations.GetCaptureSettings.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let state = await application.captureSettings.state()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonCaptureSettingsWire.response(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func changeCaptureSettings(
        _ input: Operations.ChangeCaptureSettings.Input,
    ) async throws -> Operations.ChangeCaptureSettings.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.CaptureSettingsChange = switch input.body {
            case let .json(request): request
            }
            let state = try await application.captureSettings.change(
                recordsDeviceSound: request.recordsDeviceSound,
                soundReminderSuppressed: request.soundReminderSuppressed
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonCaptureSettingsWire.response(
                    state,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getPlatformSetup(
        _ input: Operations.GetPlatformSetup.Input,
    ) async throws -> Operations.GetPlatformSetup.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let snapshot = await application.platformSetup.snapshot()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonPlatformSetupWire.response(
                    snapshot,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func startPlatformSetup(
        _ input: Operations.StartPlatformSetup.Input,
    ) async throws -> Operations.StartPlatformSetup.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PlatformSetupStartRequest = switch input.body {
            case let .json(request): request
            }
            let job = try await application.platformSetup.start(
                platform: DaemonPlatformSetupWire.platform(request.platform),
                confirm: request.confirm,
                build: request.build,
                model: request.model,
                acceptedLicenses: request.acceptedLicenses ?? [],
                systemVersion: request.systemVersion,
                deviceName: request.deviceName,
                components: request.components ?? []
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonPlatformSetupWire.jobResponse(
                    job,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getPlatformSetupLicense(
        _ input: Operations.GetPlatformSetupLicense.Input,
    ) async throws -> Operations.GetPlatformSetupLicense.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let text = try await application.platformSetup.licenseText(
                platform: DaemonPlatformSetupWire.platform(input.query.platform),
                id: input.path.id
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonPlatformSetupWire.licenseResponse(
                    id: input.path.id,
                    text: text,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func cancelPlatformSetup(
        _ input: Operations.CancelPlatformSetup.Input,
    ) async throws -> Operations.CancelPlatformSetup.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.PlatformSetupCancelRequest = switch input.body {
            case let .json(request): request
            }
            let job = await application.platformSetup.cancel(
                platform: DaemonPlatformSetupWire.platform(request.platform)
            )
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonPlatformSetupWire.cancelResponse(
                    job,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func detectPlatformSetup(
        _ input: Operations.DetectPlatformSetup.Input,
    ) async throws -> Operations.DetectPlatformSetup.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let snapshot = await application.platformSetup.detect()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonPlatformSetupWire.response(
                    snapshot,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func getToolsets(
        _ input: Operations.GetToolsets.Input,
    ) async throws -> Operations.GetToolsets.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let settings = await application.toolsets.settings()
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonToolsetsWire.response(
                    settings,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func setToolsets(
        _ input: Operations.SetToolsets.Input,
    ) async throws -> Operations.SetToolsets.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let request: Components.Schemas.ToolsetsRequest = switch input.body {
            case let .json(request): request
            }
            let settings = try await application.toolsets.replace(ids: request.enabled)
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonToolsetsWire.response(
                    settings,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion
                ))
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input,
    ) async throws -> Operations.ShutdownDaemon.Output {
        let context = requestContext(for: input.headers.xTrailProtocolVersion)
        do {
            let context = try context.get()
            let health = await application.health()
            let shutdownTask = await application.beginShutdown()
            await shutdownObserver(shutdownTask)
            return .accepted(.init(
                headers: .init(xTrailProtocolVersion: context.protocolText),
                body: .json(DaemonWireMapper.shutdown(
                    daemonBootID: health.daemonBootID,
                    correlationID: context.correlationID,
                    protocolVersion: context.protocolVersion,
                )),
            ))
        } catch {
            let failure = errorResponse(error, context: context)
            return .default(statusCode: failure.statusCode, failure.response)
        }
    }

    struct RequestContext: Sendable {
        let correlationID: String
        let protocolVersion: ProtocolVersion

        var protocolText: String {
            DaemonWireProtocol.text(for: protocolVersion)
        }
    }

    func requestContext(for requestedVersion: String) -> Result<RequestContext, any Error> {
        do {
            let selectedVersion: ProtocolVersion = if let negotiated = DaemonWireRequestContext.selectedProtocolVersion {
                negotiated
            } else {
                try DaemonWireProtocol.negotiate(requestedVersion)
            }
            return .success(.init(
                correlationID: DaemonWireRequestContext.correlationID
                    ?? correlationGenerator.makeCorrelationID(),
                protocolVersion: selectedVersion,
            ))
        } catch {
            return .failure(error)
        }
    }

    private func applicationOwner(
        clientKind: Components.Schemas.ClientKind,
        clientInstanceID: String,
        operation: String,
        correlationID: String,
    ) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: DaemonWireMapper.sessionClientKind(clientKind),
            clientInstanceID: clientInstanceID,
            operation: operation,
            correlationID: correlationID,
            clientName: DaemonWireRequestContext.clientName
        )
    }

    private func applicationOperation(
        _ request: Components.Schemas.ApplicationOperationRequest,
    ) throws -> DaemonApplicationOperation {
        func requireApplicationID() throws -> String {
            guard let value = request.applicationId else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "This application operation requires applicationId.",
                    details: [.init(key: "field", value: "applicationId")],
                )
            }
            return value
        }
        switch request.operation {
        case .select:
            return try .select(requireApplicationID())
        case .install:
            guard let path = request.bundlePath else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Application install requires bundlePath.",
                    details: [.init(key: "field", value: "bundlePath")],
                )
            }
            return .install(URL(fileURLWithPath: path))
        case .uninstall:
            return try .uninstall(requireApplicationID())
        case .launch:
            return .launch(
                request.applicationId,
                .init(relaunch: request.relaunch ?? false, arguments: request.arguments ?? []),
            )
        case .activate:
            return .activate(request.applicationId)
        case .terminate:
            return .terminate(request.applicationId)
        case .reset:
            return .reset(request.applicationId)
        case .clearData:
            return .clearData(request.applicationId)
        case .openUrl:
            guard let value = request.url,
                  let url = URL(string: value),
                  url.scheme?.isEmpty == false
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Application openURL requires an absolute URL with a scheme.",
                    details: [.init(key: "field", value: "url")],
                )
            }
            return .openURL(url)
        }
    }

    private func uuid(_ value: String) throws -> UUID {
        guard let result = UUID(uuidString: value) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The identifier must be a UUID.",
                details: [.init(key: "field", value: "id")]
            )
        }
        return result
    }

    private func locationCoordinates(
        _ source: Components.Schemas.LocationCoordinates
    ) throws -> LocationCoordinates {
        try LocationCoordinates(
            latitude: source.latitude,
            longitude: source.longitude
        )
    }

    private func locationPlace(
        _ source: Components.Schemas.SavedLocationPlace
    ) throws -> TrailTools.SavedLocationPlace {
        try TrailTools.SavedLocationPlace(
            id: uuid(source.id),
            name: source.name,
            detail: source.detail,
            coordinates: locationCoordinates(source.coordinates),
            placeID: source.placeId,
            pinned: source.pinned,
            lastUsedAt: source.lastUsedAt,
            createdAt: source.createdAt,
            updatedAt: source.updatedAt
        )
    }

    /// A place a client sends (a picked result, a map point): invalid values are the caller's
    /// mistake, not a daemon failure.
    private func tripPlace(_ source: Components.Schemas.LocationPlace) throws -> TrailTools.LocationPlace {
        do {
            return try TrailTools.LocationPlace(
                name: source.name,
                detail: source.detail,
                coordinates: locationCoordinates(source.coordinates),
                placeID: source.placeId
            )
        } catch let error as LocationPlacesError {
            throw TrailError(
                code: .invalidArgument,
                message: error.description,
                details: [.init(key: "reason", value: "location_place_invalid")]
            )
        }
    }

    private func travelMode(_ source: Components.Schemas.LocationTravelMode?) throws -> TrailTools.LocationTravelMode {
        guard let source, let mode = TrailTools.LocationTravelMode(rawValue: source.rawValue) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A travel mode (walk, run, bike or car) is required.",
                details: [.init(key: "field", value: "mode")]
            )
        }
        return mode
    }

    /// Exactly one of `place`, `coordinates`, `placeId` or `query`.
    private func tripDestination(
        _ source: Components.Schemas.LocationTripDestination
    ) throws -> LocationTripDestination {
        var choices: [LocationTripDestination] = []
        if let place = source.place { choices.append(.place(try tripPlace(place))) }
        if let coordinates = source.coordinates { choices.append(.coordinates(try locationCoordinates(coordinates))) }
        if let placeID = source.placeId { choices.append(.placeID(placeID)) }
        if let query = source.query { choices.append(.query(query)) }
        guard choices.count == 1, let destination = choices.first else {
            throw TrailError(
                code: .invalidArgument,
                message: "A destination is exactly one of place, coordinates, placeId or query.",
                details: [.init(key: "field", value: "destination")]
            )
        }
        return destination
    }

    private func networkCondition(
        _ source: Components.Schemas.NetworkCondition
    ) throws -> TrailTools.NetworkCondition {
        let profile: TrailTools.NetworkConditionProfile = switch source.profile {
        case .unlimited: .unlimited
        case .wifi: .wifi
        case ._4g: .fourG
        case ._3g: .threeG
        case .edge: .edge
        case .offline: .offline
        case .custom: .custom
        }
        return try TrailTools.NetworkCondition(
            profile: profile,
            downKbps: source.downKbps,
            upKbps: source.upKbps,
            latencyMilliseconds: source.latencyMs,
            loss: source.loss,
            offline: source.offline
        )
    }

    private func appDataOwner(
        _ clientKind: Components.Schemas.ClientKind,
        _ clientInstanceID: String,
        _ operation: String,
        _ context: RequestContext,
    ) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: DaemonWireMapper.sessionClientKind(clientKind),
            clientInstanceID: clientInstanceID,
            operation: "tools.appData.\(operation)",
            correlationID: context.correlationID,
            clientName: DaemonWireRequestContext.clientName
        )
    }


    private func cameraOwner(
        _ wire: Components.Schemas.CameraDeviceRequest,
        operation: String,
        context: RequestContext,
    ) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: DaemonWireMapper.sessionClientKind(wire.clientKind),
            clientInstanceID: wire.clientInstanceId,
            operation: operation,
            correlationID: context.correlationID,
            clientName: DaemonWireRequestContext.clientName
        )
    }

    func errorResponse(
        _ error: any Error,
        context: Result<RequestContext, any Error>,
    ) -> (statusCode: Int, response: Components.Responses.ErrorResponse) {
        let successfulContext = try? context.get()
        return DaemonWireMapper.errorResponse(
            error,
            correlationID: successfulContext?.correlationID
                ?? DaemonWireRequestContext.correlationID
                ?? correlationGenerator.makeCorrelationID(),
            protocolVersion: successfulContext?.protocolVersion ?? .current,
        )
    }
}

/// Diagnostic channel for the daemon side of Perception requests (timings in debug).
enum DaemonPerceptionLog {
    static let logger = TrailLogger(.daemon, "perception")
}
