import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop runtime operability")
struct DesktopRuntimeOperabilityControllerTests {
    @Test("Bootstrap retries only a daemon that did not answer, with a capped backoff")
    func bootstrapRetryPolicy() {
        let policy = DesktopBootstrapRetryPolicy(delays: [.seconds(2), .seconds(5), .seconds(30)])
        func error(_ kind: PresentationError.Kind, retryable: Bool) -> PresentationError {
            PresentationError(
                kind: kind,
                localizationKey: "error.unexpected",
                technicalCode: "test",
                retryable: retryable
            )
        }

        #expect(policy.retries(error(.timeout, retryable: false)))
        #expect(policy.retries(error(.daemon, retryable: true)))
        #expect(!policy.retries(error(.daemon, retryable: false)))
        #expect(!policy.retries(error(.invalidRequest, retryable: true)))
        #expect(!policy.retries(error(.unexpected, retryable: true)))
        #expect(policy.delay(beforeRetry: 1) == .seconds(2))
        #expect(policy.delay(beforeRetry: 2) == .seconds(5))
        #expect(policy.delay(beforeRetry: 3) == .seconds(30))
        #expect(policy.delay(beforeRetry: 50) == .seconds(30))
        #expect(DesktopBootstrapRetryPolicy(delays: []).delay(beforeRetry: 1) > .zero)
    }

    @MainActor
    @Test("One ready platform passes the initial gate and later degradation does not reopen it")
    func initialGateIsMonotonic() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.updateDeviceCatalog(.empty)
        controller.reprobe(selectedDeviceID: nil)

        #expect(await operabilityEventually {
            controller.phase == .ready && controller.hasPassedInitialGate
        })
        #expect(!controller.requiresInitialGate)

        await service.setHostReadiness(.blocked)
        controller.reprobe(selectedDeviceID: nil)

        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(!controller.requiresInitialGate)
        #expect(controller.showsDegradationBanner)
        await controller.stop()?.value
    }

    @MainActor
    @Test("A newer Trail after the initial gate shows the gate again, not the banner")
    func newerTrailAfterInitialGateShowsGate() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let controller = DesktopRuntimeOperabilityController(service: service)
        controller.updateDeviceCatalog(.empty)
        controller.reprobe(selectedDeviceID: nil)
        #expect(await operabilityEventually {
            controller.phase == .ready && controller.hasPassedInitialGate
        })

        let newer = PresentationError.map(TrailClientError(
            code: .daemonUnavailable,
            message: "A newer Trail (0.9.0) is running.",
            retryable: false,
            details: [
                .init(key: "reason", value: "newer_daemon_running"),
                .init(key: "daemonVersion", value: "0.9.0"),
                .init(key: "clientVersion", value: "0.8.0"),
                .init(key: "clientChannel", value: "app"),
                .init(key: "remedy", value: "Download the latest release"),
            ]
        ))
        #expect(newer.newerTrail != nil)
        controller.recordFailure(newer)
        #expect(controller.isBlockedByNewerTrail)
        #expect(controller.requiresGate)
        #expect(!controller.showsDegradationBanner)

        // Any other failure after the gate stays a banner over the canvas.
        controller.recordFailure(PresentationError.map(TrailClientError(
            code: .timeout,
            message: "The daemon lifecycle deadline expired."
        )))
        #expect(!controller.requiresGate)
        #expect(controller.showsDegradationBanner)
        await controller.stop()?.value
    }

    @MainActor
    @Test("An Android SDK without an AVD is setup while iOS runs, never a degraded runtime")
    func platformWithoutDevicesIsInformationalWhileAnotherRuns() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.reprobe(selectedDeviceID: nil)

        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(!controller.showsDegradationBanner)
        #expect(controller.snapshot?.diagnostics.isEmpty == true)
        await controller.stop()?.value
    }

    @Test("A physical adapter without a usable device is missing devices only, never a silent adb server")
    func physicalAdapterWithoutDevicesIsMissingDevicesOnly() {
        func probe(_ status: DesktopHostReadinessStatus, _ code: String) -> DesktopHostReadinessProbe {
            DesktopHostReadinessProbe(
                adapterID: "android-device",
                platform: .android,
                status: status,
                availableDeviceCount: 0,
                diagnosticCode: code,
                isPhysical: true
            )
        }
        #expect(probe(.blocked, "physical_device_none_connected").isMissingDevicesOnly)
        #expect(probe(.blocked, "physical_device_not_ready").isMissingDevicesOnly)
        #expect(probe(.blocked, "host_platform_has_no_devices").isMissingDevicesOnly)
        #expect(!probe(.unavailable, "adb_server_unavailable").isMissingDevicesOnly)
        #expect(!probe(.blocked, "adb_server_unavailable").isMissingDevicesOnly)
    }

    @MainActor
    @Test("An absent Android toolchain is informational and never raises the banner")
    func notConfiguredPlatformIsInformational() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        await service.setHostReadiness(.androidNotConfigured)
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.reprobe(selectedDeviceID: nil)

        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(controller.hasPassedInitialGate)
        #expect(!controller.showsDegradationBanner)
        #expect(!controller.requiresConfiguration)
        #expect(controller.snapshot?.diagnostics.isEmpty == true)
        #expect(controller.notConfiguredPlatforms.map(\.platform) == [.android])
        await controller.stop()?.value
    }

    @MainActor
    @Test("Zero configured platforms is a configuration state, not degradation")
    func zeroConfiguredPlatformsRequireConfiguration() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        await service.setHostReadiness(.noneConfigured)
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.reprobe(selectedDeviceID: nil)

        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(controller.requiresConfiguration)
        #expect(controller.requiresInitialGate)
        #expect(controller.snapshot?.isDegraded == false)
        #expect(controller.statusTitle.key == "runtime.status.configuration_required")
        #expect(controller.notConfiguredPlatforms.map(\.platform) == [.iOS, .android])
        await controller.stop()?.value
    }

    @MainActor
    @Test("A configured platform that fails still degrades the runtime")
    func configuredPlatformFailureDegrades() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        await service.setHostReadiness(.androidBroken)
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.reprobe(selectedDeviceID: nil)

        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(controller.showsDegradationBanner)
        #expect(!controller.requiresConfiguration)
        await controller.stop()?.value
    }

    @MainActor
    @Test("Selected-device Tool diagnostics participate in the projection")
    func selectedDeviceCapabilitiesAreProjected() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        await service.setHostReadiness(.allReady)
        await service.setToolCapabilities([DesktopRuntimeToolCapability(
            capabilityID: "camera",
            status: .degraded,
            operations: [],
            diagnosticCode: "camera_runtime_degraded"
        )])
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.reprobe(selectedDeviceID: "ios:selected")

        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(await service.lastToolCapabilityDeviceID() == "ios:selected")
        #expect(controller.snapshot?.diagnostics.contains {
            $0.source == .toolCapabilities && $0.code == "camera_runtime_degraded"
        } == true)
        #expect(!controller.showsDegradationBanner)
        await controller.stop()?.value
    }

    @MainActor
    @Test("A phone is asked for its tools only while in use")
    func idlePhoneIsNotAskedForItsTools() async {
        func catalog(_ state: DesktopDeviceUsageState) -> DesktopDeviceCatalog {
            var phone = DesktopDevice(
                id: "android-device:TESTSERIAL01",
                reference: "TESTSERIAL01",
                platform: .android,
                name: "Example Phone",
                runtime: nil,
                state: .started,
                readiness: .ready,
                diagnosticCode: nil,
                isPhysical: true
            )
            phone.usage = DesktopDeviceUsage(
                state: state,
                requested: state == .inUse,
                activeOperations: 0,
                clients: []
            )
            return DesktopDeviceCatalog(devices: [phone], diagnostics: [])
        }
        let service = DesktopRuntimeOperabilityServiceSpy()
        await service.setHostReadiness(.allReady)
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.updateDeviceCatalog(catalog(.free))
        controller.reprobe(selectedDeviceID: "android-device:TESTSERIAL01")
        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(await service.lastToolCapabilityDeviceID() == nil)
        #expect(controller.snapshot?.diagnostics.contains { $0.source == .toolCapabilities } == false)

        controller.updateDeviceCatalog(catalog(.inUse))
        controller.reprobe(selectedDeviceID: "android-device:TESTSERIAL01")
        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(await service.lastToolCapabilityDeviceID() == "android-device:TESTSERIAL01")
        await controller.stop()?.value
    }

    @MainActor
    @Test("A physical Android app offers Network with debugger inspection alone")
    func androidDebugNetwork() async {
        // Regression test for #110.
        let service = DesktopRuntimeOperabilityServiceSpy()
        await service.setToolCapabilities([DesktopRuntimeToolCapability(
            capabilityID: "network",
            status: .ready,
            operations: [
                DesktopRuntimeToolOperation(operationID: "inspect", status: .ready, diagnosticCode: nil),
                DesktopRuntimeToolOperation(
                    operationID: "configure", status: .unavailable, diagnosticCode: "physical_unsupported"
                ),
            ],
            diagnosticCode: nil
        )])
        let availability = ToolAvailabilityController(
            deviceID: "android-device:TESTSERIAL03",
            isPhysical: true,
            kind: DeviceToolKind(platform: .android, isPhysical: true),
            service: service
        )
        availability.refresh()
        defer { availability.stop() }
        #expect(await operabilityEventually { availability.isReady("network", operation: "inspect") == true })
        #expect(InspectorGroup.observe.tools(availability: availability, javaScriptNetwork: false).contains(.network))
    }

    @MainActor
    @Test("An app uses the device inspector with only the operations of this instance")
    func instanceInspectorFollowsReport() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        func capability(_ id: String, _ operations: [String]) -> DesktopRuntimeToolCapability {
            .init(capabilityID: id, status: .ready, operations: operations.map {
                .init(operationID: $0, status: .ready, diagnosticCode: nil)
            }, diagnosticCode: nil)
        }
        let availability = ToolAvailabilityController(
            deviceID: "ios-instance:" + String(repeating: "f", count: 32),
            isInstance: true, instanceOperations: ["open_url"], service: service
        )
        #expect(!availability.hides(.info))
        #expect(availability.hides(.accessibilityElements))
        #expect(availability.hides(.applications))
        #expect(!availability.hides(.deepLinks))
        #expect(InspectorTool.deepLinks.group == .simulate)
        #expect(InspectorTool.screenReader.group == .inspect)
        #expect(InspectorGroup.simulate.tools(availability: availability) == [.deepLinks])
        #expect(availability.hides(.network))
        #expect(availability.hides(.logs))
        await service.setToolCapabilities([
            capability("accessibility", ["tree"]), capability("biometrics", ["match"]),
            capability("network", ["traffic.start", "traffic.stop", "traffic.events"]),
            capability("performance", ["sample"]), capability("logs", ["backfill", "follow"]),
            capability("camera", ["describe", "health", "set", "set.qr"]), capability("microphone", ["get"]),
            capability("appData", ["listSources", "readContent", "readTable"])
        ])
        availability.refresh()
        #expect(await operabilityEventually { availability.reportedOperations != nil })
        #expect(!availability.hides(.accessibilityElements))
        #expect(availability.hides(.accessibilitySettings))
        #expect(!availability.hides(.permissions))
        #expect(availability.isUnsupported("permissions"))
        #expect(!availability.hides(.network))
        #expect(!availability.hides(.performance))
        #expect(!availability.hides(.logs))
        #expect(!availability.hides(.appData))
        #expect(availability.hides(.location))
        #expect(availability.hides(.camera))
        #expect(availability.hides(.microphone))
        await service.setToolCapabilities([
            capability("camera", ["describe", "health", "set", "clear"]), capability("microphone", ["get", "set"]),
            capability("accessibility", ["settings.read"]), capability("location", ["set"])])
        availability.refresh()
        #expect(await operabilityEventually { !availability.hides(.location) })
        #expect(!availability.hides(.camera))
        #expect(!availability.hides(.microphone))
        #expect(!availability.hides(.accessibilitySettings))
        #expect(availability.hides(.accessibilityElements))
        #expect(availability.hides(.permissions))
        availability.stop()
    }

    @MainActor
    @Test("A workspace whose phone left use keeps its last tool report and asks for no other")
    func toolReportWaitsForUse() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let availability = ToolAvailabilityController(
            deviceID: "android-device:TESTSERIAL02",
            isPhysical: true,
            service: service
        )
        var inUse = false
        availability.allowsRefresh = { inUse }

        availability.refresh()
        #expect(availability.isRefreshing == false)

        inUse = true
        availability.refresh()
        #expect(await operabilityEventually { availability.reportedOperations != nil })
        #expect(await service.lastToolCapabilityDeviceID() == "android-device:TESTSERIAL02")
        availability.stop()
    }

    @MainActor
    @Test("Live Session ownership updates activities and stop awaits observation close")
    func liveActivitiesAndDeterministicStop() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let controller = DesktopRuntimeOperabilityController(service: service)
        let activity = DesktopRuntimeActivity(
            id: "owner:session-1:owner-1",
            deviceID: "ios:selected",
            sessionID: "session-1",
            generation: 2,
            source: .owner,
            ownerID: "owner-1",
            clientKind: "desktop",
            operation: "camera.follow",
            claimKinds: ["camera"],
            acquiredMonotonicNanoseconds: 20
        )

        controller.reprobe(selectedDeviceID: "ios:selected")
        #expect(await operabilityEventually {
            guard controller.phase == .ready else { return false }
            return await service.activityObservationOpenCount() == 1
        })

        controller.reprobe(selectedDeviceID: "ios:selected")
        #expect(await operabilityEventually { controller.phase == .ready })
        #expect(await service.activityObservationOpenCount() == 1)

        await service.publishActivities([activity])
        #expect(await operabilityEventually {
            controller.snapshot?.activities == [activity]
        })

        await controller.stop()?.value
        #expect(await service.activityObservationCloseCount() == 1)

        #expect(controller.snapshot?.activities.isEmpty == true)
        await service.publishActivities([activity])
        await Task.yield()
        #expect(controller.snapshot?.activities.isEmpty == true)
    }

    @MainActor
    @Test("Activity observation failure is diagnosed and a later snapshot recovers")
    func activityObservationFailureRecovers() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.reprobe(selectedDeviceID: nil)
        #expect(await operabilityEventually {
            guard controller.phase == .ready else { return false }
            return await service.activityObservationOpenCount() == 1
        })

        await service.publishActivityFailure(PresentationError(
            kind: .unexpected,
            localizationKey: "error.daemon_unavailable",
            technicalCode: "sessions_temporarily_unavailable",
            retryable: true
        ))
        #expect(await operabilityEventually {
            controller.snapshot?.diagnostics.contains {
                $0.source == .sessions && $0.code == "sessions_temporarily_unavailable"
            } == true
        })

        await service.publishActivities([])
        #expect(await operabilityEventually {
            controller.snapshot?.diagnostics.contains { $0.source == .sessions } == false
        })
        await controller.stop()?.value
    }

    @MainActor
    @Test("Losing the daemon asks the owner to reconnect and never degrades the runtime")
    func daemonLossReconnectsInsteadOfDegrading() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let controller = DesktopRuntimeOperabilityController(service: service)
        var reconnectRequests = 0
        controller.onDaemonConnectionLost = { reconnectRequests += 1 }

        controller.reprobe(selectedDeviceID: nil)
        #expect(await operabilityEventually {
            guard controller.phase == .ready else { return false }
            return await service.activityObservationOpenCount() == 1
        })

        await service.publishActivityFailure(PresentationError(
            kind: .daemon,
            localizationKey: "error.daemon_unavailable",
            technicalCode: "session_observation_closed",
            retryable: true
        ))
        #expect(await operabilityEventually { reconnectRequests == 1 })
        #expect(controller.snapshot?.diagnostics.contains { $0.source == .sessions } == false)
        await controller.stop()?.value
    }

    @MainActor
    @Test("A stale observation resumes on the same stream and the diagnostic clears")
    func staleObservationResumesWithoutReopening() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.reprobe(selectedDeviceID: nil)
        #expect(await operabilityEventually {
            guard controller.phase == .ready else { return false }
            return await service.activityObservationOpenCount() == 1
        })

        await service.publishActivityFailure(PresentationError(
            kind: .unexpected,
            localizationKey: "error.daemon_unavailable",
            technicalCode: "sessions_temporarily_unavailable",
            retryable: true
        ))
        #expect(await operabilityEventually {
            controller.snapshot?.diagnostics.contains { $0.source == .sessions } == true
        })

        // The client reconnected and nothing changed: the same stream says so, nothing reopens.
        await service.publishActivitiesCurrent()
        #expect(await operabilityEventually {
            controller.snapshot?.diagnostics.contains { $0.source == .sessions } == false
        })
        #expect(await service.activityObservationOpenCount() == 1)
        await controller.stop()?.value
    }

    @MainActor
    @Test("Explicit reprobe reopens a completed compatibility observation")
    func explicitReprobeReopensCompletedObservation() async {
        let service = DesktopRuntimeOperabilityServiceSpy()
        let controller = DesktopRuntimeOperabilityController(service: service)

        controller.reprobe(selectedDeviceID: nil)
        #expect(await operabilityEventually {
            await service.activityObservationOpenCount() == 1
        })
        await service.finishActivityObservation()
        #expect(await operabilityEventually {
            guard !controller.isObservingRuntimeActivities else { return false }
            return await service.activityObservationCloseCount() == 1
        })

        controller.reprobe(selectedDeviceID: nil)
        #expect(await operabilityEventually {
            await service.activityObservationOpenCount() == 2
        })
        await controller.stop()?.value
        #expect(await service.activityObservationCloseCount() == 2)
    }

    @Test("Activities come only from canonical owners and claims")
    func activitiesUseSessionOwnership() {
        let owner = SessionOwner(
            ownerID: "owner-1",
            clientKind: .desktop,
            clientInstanceID: "desktop-1",
            operation: "camera.follow",
            correlationID: "correlation-1",
            acquiredMonotonicNanoseconds: 20
        )
        let sessions = [
            session(id: "idle", owners: [], claims: []),
            session(
                id: "active",
                owners: [owner],
                claims: [
                    SessionClaim(claimID: "claim-owned", kind: "camera", ownerID: owner.ownerID),
                    SessionClaim(claimID: "claim-orphan", kind: "logs", ownerID: "owner-gone"),
                ]
            ),
        ]

        let activities = TrailDesktopService.runtimeActivities(sessions)

        #expect(activities.count == 2)
        #expect(!activities.contains { $0.sessionID == "idle" })
        #expect(activities.first(where: { $0.ownerID == owner.ownerID })?.claimKinds == ["camera"])
        #expect(activities.first(where: { $0.source == .claim })?.operation == "logs")
    }

    private func session(
        id: String,
        owners: [SessionOwner],
        claims: [SessionClaim]
    ) -> SessionSnapshot {
        SessionSnapshot(
            deviceID: "ios:\(id)",
            sessionID: id,
            daemonBootID: "boot-1",
            generation: 1,
            bootIdentity: nil,
            state: .ready,
            readiness: .ready,
            owners: owners,
            claims: claims,
            refcount: owners.count,
            health: .healthy,
            createdMonotonicNanoseconds: 1,
            idleSinceMonotonicNanoseconds: owners.isEmpty && claims.isEmpty ? 2 : nil,
            lastFailure: nil,
            staleReleaseCount: 0
        )
    }
}

@MainActor
private func operabilityEventually(
    attempts: Int = 20_000,
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        await Task.yield()
    }
    return false
}

private actor DesktopRuntimeOperabilityServiceSpy: DesktopRuntimeOperabilityServicing {
    enum Readiness {
        case ready
        case allReady
        case androidNotConfigured
        case noneConfigured
        case androidBroken
        case blocked
    }

    private var readiness: Readiness = .ready
    private var readinessContinuation:
        AsyncThrowingStream<DesktopObserved<DesktopHostReadiness>, any Error>.Continuation?
    private var toolCapabilities: [DesktopRuntimeToolCapability] = []
    private var requestedToolDeviceID: String?
    private var activityContinuation:
        AsyncThrowingStream<DesktopObserved<[DesktopRuntimeActivity]>, any Error>.Continuation?
    private var activityOpenCount = 0
    /// Counted where the stream terminates (consumer gone or stream finished), synchronously.
    private let activityCloseCount = ActivityObservationCloseCounter()

    /// Readiness is pushed: a later change reaches the open observation without any reprobe.
    func setHostReadiness(_ readiness: Readiness) async {
        self.readiness = readiness
        guard let readinessContinuation, let value = try? await hostReadiness() else { return }
        readinessContinuation.yield(.value(value))
    }

    func setToolCapabilities(_ capabilities: [DesktopRuntimeToolCapability]) {
        toolCapabilities = capabilities
    }

    func lastToolCapabilityDeviceID() -> String? { requestedToolDeviceID }

    func activityObservationOpenCount() -> Int { activityOpenCount }

    func activityObservationCloseCount() -> Int { activityCloseCount.value.withLock { $0 } }

    func publishActivities(_ activities: [DesktopRuntimeActivity]) {
        activityContinuation?.yield(.value(activities))
    }

    /// The connection dropped; the client below is reconnecting.
    func publishActivityFailure(_ error: PresentationError) {
        activityContinuation?.yield(.stale(error))
    }

    /// Reconnected and the activities did not change.
    func publishActivitiesCurrent() {
        activityContinuation?.yield(.current)
    }

    func finishActivityObservation() {
        activityContinuation?.finish()
    }

    func daemonStatus() async -> DaemonPresentationState {
        .running(DesktopDaemonIdentity(
            bootID: "boot-1",
            processID: 42,
            baseURL: URL(string: "http://127.0.0.1:42700")!,
            protocolVersion: "0.1"
        ))
    }

    func daemonHealth() async throws -> DesktopDaemonHealth? {
        DesktopDaemonHealth(
            bootID: "boot-1",
            adapters: [DesktopDaemonAdapterHealth(
                adapterID: "ios-provider",
                status: .ready,
                diagnosticCode: nil
            )]
        )
    }

    func observeHostReadiness() async -> AsyncThrowingStream<DesktopObserved<DesktopHostReadiness>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<DesktopObserved<DesktopHostReadiness>, any Error>
            .makeStream()
        readinessContinuation = continuation
        do {
            continuation.yield(.value(try await hostReadiness()))
        } catch {
            continuation.finish(throwing: error)
        }
        return stream
    }

    func hostReadiness() async throws -> DesktopHostReadiness {
        switch readiness {
        case .ready:
            DesktopHostReadiness(
                canUseTrail: true,
                probes: [
                    DesktopHostReadinessProbe(
                        adapterID: "ios-provider",
                        platform: .iOS,
                        status: .ready,
                        availableDeviceCount: 1,
                        diagnosticCode: nil
                    ),
                    DesktopHostReadinessProbe(
                        adapterID: "android-provider",
                        platform: .android,
                        status: .blocked,
                        availableDeviceCount: 0,
                        diagnosticCode: "host_platform_has_no_devices"
                    ),
                ]
            )
        case .allReady:
            DesktopHostReadiness(
                canUseTrail: true,
                probes: [
                    DesktopHostReadinessProbe(
                        adapterID: "ios-provider",
                        platform: .iOS,
                        status: .ready,
                        availableDeviceCount: 1,
                        diagnosticCode: nil
                    ),
                    DesktopHostReadinessProbe(
                        adapterID: "android-provider",
                        platform: .android,
                        status: .ready,
                        availableDeviceCount: 1,
                        diagnosticCode: nil
                    ),
                ]
            )
        case .blocked:
            DesktopHostReadiness(
                canUseTrail: false,
                probes: [DesktopHostReadinessProbe(
                    adapterID: "ios-provider",
                    platform: .iOS,
                    status: .blocked,
                    availableDeviceCount: 0,
                    diagnosticCode: "host_platform_has_no_devices"
                )]
            )
        case .androidNotConfigured:
            DesktopHostReadiness(
                canUseTrail: true,
                probes: [Self.readyIOSProbe, Self.androidNotConfiguredProbe]
            )
        case .noneConfigured:
            DesktopHostReadiness(
                canUseTrail: false,
                probes: [
                    DesktopHostReadinessProbe(
                        adapterID: "ios-provider",
                        platform: .iOS,
                        status: .notConfigured,
                        availableDeviceCount: 0,
                        diagnosticCode: "host_platform_not_configured",
                        setupReason: .xcodeNotInstalled
                    ),
                    Self.androidNotConfiguredProbe,
                ],
                configurationRequired: true
            )
        case .androidBroken:
            DesktopHostReadiness(
                canUseTrail: true,
                probes: [
                    Self.readyIOSProbe,
                    DesktopHostReadinessProbe(
                        adapterID: "android-provider",
                        platform: .android,
                        status: .unavailable,
                        availableDeviceCount: 0,
                        diagnosticCode: "host_readiness_probe_failed"
                    ),
                ]
            )
        }
    }

    private static let readyIOSProbe = DesktopHostReadinessProbe(
        adapterID: "ios-provider",
        platform: .iOS,
        status: .ready,
        availableDeviceCount: 1,
        diagnosticCode: nil
    )

    private static let androidNotConfiguredProbe = DesktopHostReadinessProbe(
        adapterID: "android-provider",
        platform: .android,
        status: .notConfigured,
        availableDeviceCount: 0,
        diagnosticCode: "host_platform_not_configured",
        setupReason: .androidSDKNotFound
    )

    func deviceCatalog() async throws -> DesktopDeviceCatalog { .empty }

    func runtimeActivities() async throws -> [DesktopRuntimeActivity] { [] }

    func observeRuntimeActivities() async -> AsyncThrowingStream<DesktopObserved<[DesktopRuntimeActivity]>, any Error> {
        let (updates, continuation) = AsyncThrowingStream.makeStream(
            of: DesktopObserved<[DesktopRuntimeActivity]>.self,
            throwing: (any Error).self
        )
        let closeCount = activityCloseCount
        continuation.onTermination = { _ in
            closeCount.value.withLock { $0 += 1 }
        }
        activityContinuation = continuation
        activityOpenCount += 1
        return updates
    }

    func runtimeToolCapabilities(
        deviceID: String
    ) async throws -> [DesktopRuntimeToolCapability] {
        requestedToolDeviceID = deviceID
        return toolCapabilities
    }
}

private final class ActivityObservationCloseCounter: Sendable {
    let value = Mutex(0)
}
