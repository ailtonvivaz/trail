import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Network controller")
struct NetworkControllerTests {
    @MainActor
    @Test("A refused automatic Metro start leaves manual inspection available")
    func refusedMetroStart() async {
        var capability = readyNetworkCapability
        capability.supportsDebugInspection = true
        let service = NetworkServiceSpy(
            capability: capability,
            startState: debugState(),
            reactNative: connectedReactNative,
            openPlans: [.source(NetworkTestSource())]
        )
        await service.refuseMetro()
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await service.startModes == [true])
        #expect(!controller.usesJavaScriptSource)
        #expect(controller.canStart)
        #expect(controller.usesDebugSource)
        await controller.startTraffic()
        #expect(await service.startModes == [true, false])
        await controller.deactivate()
    }

    @MainActor
    @Test("Retry starts a new debug capture and switching apps clears the failed one")
    func failedDebugCapture() async {
        let failed = debugState(lifecycle: .failed)
        let first = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: debugState(),
            startState: debugState(),
            openPlans: [.source(first), .source(NetworkTestSource())]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })
        await service.setState(failed)
        #expect(await eventually {
            if case .failed = controller.presentationState { return true }
            return false
        })
        #expect(await service.startModes.isEmpty)
        await controller.retry()
        #expect(await service.startModes == [false])
        #expect(controller.trafficState?.lifecycle == .intercepting)
        await controller.deactivate()

        let other = NetworkServiceSpy(state: failed)
        let switched = makeController(service: other)
        await switched.activate(applicationID: "app.two")
        #expect(await other.snapshot().stopCalls == 1)
        #expect(switched.canStart)
        #expect(switched.trafficState?.lifecycle == .off)
        await switched.deactivate()
    }

    @MainActor
    @Test("After a debugger disconnect the tab follows a stop and a new capture from another client")
    func followsExternalDebugRestart() async {
        // Regression test for #110.
        let first = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: debugState(),
            openPlans: [.source(first), .source(NetworkTestSource())]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })
        await service.setState(debugState(lifecycle: .failed))
        await first.yield(.closed(sequence: 1, reason: .trafficStopped))
        #expect(await eventually { await first.closeCallCount() == 1 })
        #expect(await eventually {
            if case .failed = controller.presentationState { return true }
            return false
        })

        await service.setState(offState())
        #expect(await eventually { controller.presentationState == .ready })
        await service.setState(debugState(trafficID: "traffic-2"))
        #expect(await eventually { controller.presentationState == .intercepting })
        #expect(await service.snapshot().openTrafficIDs == ["traffic-1", "traffic-2"])
        #expect(await service.startModes.isEmpty)
        await controller.deactivate()
    }

    @MainActor
    @Test("A tab opened after a debugger disconnect adopts an external restart")
    func opensOnFailedInspection() async {
        // Regression test for #110.
        let service = NetworkServiceSpy(
            state: debugState(lifecycle: .failed),
            openPlans: [.source(NetworkTestSource())]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        await service.setState(debugState(trafficID: "traffic-2"))
        #expect(await eventually { controller.presentationState == .intercepting })
        #expect(await service.snapshot().openTrafficIDs == ["traffic-2"])
        await controller.deactivate()
    }

    @MainActor
    @Test("Retry after a busy Android debugger repeats the explicit start")
    func retriesRefusedInspection() async {
        // Regression test for #110.
        let service = NetworkServiceSpy(startState: debugState(), openPlans: [.source(NetworkTestSource())])
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        await service.refuseNextInspection()
        await controller.startTraffic()
        guard case let .failed(error) = controller.presentationState else {
            Issue.record("Expected the debugger refusal")
            return
        }
        #expect(error.retryable)
        await controller.retry()
        #expect(await service.startModes == [false, false])
        #expect(await eventually { controller.presentationState == .intercepting })
        await controller.deactivate()
    }

    @MainActor
    @Test("A missing application stays local")
    func requiresApplication() async {
        let service = NetworkServiceSpy()
        let controller = makeController(service: service)

        await controller.activate(applicationID: nil)

        #expect(controller.presentationState == .requiresApplication)
        #expect(await service.snapshot().capabilityCalls == 0)
        #expect(await service.snapshot().stateCalls == 0)
    }

    @MainActor
    @Test("Deactivation closes only the observer and reactivation resumes the same traffic")
    func deactivationDoesNotStopTraffic() async {
        let first = NetworkTestSource()
        let second = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: interceptingState(),
            openPlans: [.source(first), .source(second)]
        )
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })
        await first.yield(.event(sequence: 2, event: requestEvent("flow-one")))
        await first.yield(.dropped(sequence: 3, count: 5))
        #expect(await eventually { controller.flows.count == 1 && controller.droppedEventCount == 5 })

        await controller.deactivate()
        #expect(controller.presentationState == .inactive(intercepting: true))
        #expect(await first.closeCallCount() == 1)
        #expect(await service.snapshot().stopCalls == 0)

        await controller.activate(applicationID: "app.one")
        #expect(await eventually {
            let snapshot = await service.snapshot()
            return controller.presentationState == .intercepting
                && snapshot.openTrafficIDs.count == 2
        })
        #expect(controller.flows.first?.id == "flow-one")
        await controller.deactivate()
        #expect(await second.closeCallCount() == 1)
    }

    @MainActor
    @Test("A suspended deactivation cannot overwrite a newer activation")
    func staleDeactivationCannotOverwriteReactivation() async {
        let closeGate = NetworkTestGate()
        let first = NetworkTestSource(closeGate: closeGate)
        let second = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: interceptingState(),
            openPlans: [.source(first), .source(second)]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })

        let staleDeactivation = Task { @MainActor in
            await controller.deactivate()
        }
        #expect(await eventually { await first.closeCallCount() == 1 })

        await controller.activate(applicationID: "app.one")
        #expect(await eventually {
            let snapshot = await service.snapshot()
            return controller.presentationState == .intercepting
                && snapshot.openTrafficIDs.count == 2
        })

        await closeGate.open()
        await staleDeactivation.value

        #expect(controller.presentationState == .intercepting)
        #expect(await service.snapshot().stopCalls == 0)
        await controller.deactivate()
        #expect(await second.closeCallCount() == 1)
    }

    @MainActor
    @Test("Reattach is explicit, relaunches once, polls verification, then observes")
    func explicitReattach() async {
        let service = NetworkServiceSpy(
            state: offState(),
            startState: reattachState(),
            afterRelaunchState: interceptingState(),
            openPlans: [.source(NetworkTestSource()), .source(NetworkTestSource())]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")

        await controller.startTraffic()
        #expect(controller.presentationState == .requiresRelaunch)
        #expect(await service.snapshot().relaunchCalls == 0)

        await controller.confirmRelaunchAndAttach()
        #expect(await eventually { controller.presentationState == .intercepting })
        let snapshot = await service.snapshot()
        #expect(snapshot.startApplications == ["app.one"])
        #expect(snapshot.relaunchCalls == 1)
        // Open while waiting for the relaunch (B7), and again after it.
        #expect(snapshot.openTrafficIDs == ["traffic-1", "traffic-1"])
        await controller.deactivate()
    }

    @MainActor
    @Test("A traffic started elsewhere (CLI, MCP) shows in the open tab without reopening it (B7)")
    func idleTabAdoptsATrafficStartedElsewhere() async {
        let service = NetworkServiceSpy(state: offState(), openPlans: [.source(NetworkTestSource())])
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .ready })

        await service.setState(interceptingState())
        #expect(await eventually { controller.presentationState == .intercepting })
        #expect(await service.snapshot().startApplications.isEmpty)
        await controller.deactivate()
    }

    @MainActor
    @Test("Relaunched elsewhere (CLI, MCP, the app), the open tab leaves Relaunch by itself (B7)")
    func reattachFollowsARelaunchElsewhere() async {
        let service = NetworkServiceSpy(state: reattachState(), openPlans: [.source(NetworkTestSource())])
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .requiresRelaunch })

        await service.setState(interceptingState())
        #expect(await eventually { controller.presentationState == .intercepting })
        #expect(await service.snapshot().relaunchCalls == 0)
        await controller.deactivate()
    }

    @MainActor
    @Test("Stop closes the observer and is the only path that stops traffic")
    func explicitStop() async {
        let source = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: interceptingState(),
            stopState: offState(),
            openPlans: [.source(source)]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })

        await controller.stopTraffic()

        #expect(controller.presentationState == .ready)
        #expect(controller.trafficState?.lifecycle == .off)
        #expect(await source.closeCallCount() == 1)
        #expect(await service.snapshot().stopCalls == 1)
    }

    @MainActor
    @Test("A suspended Stop cannot terminate the traffic owned by a newer observer")
    func staleStopCannotTerminateNewObserverOwnership() async {
        let closeGate = NetworkTestGate()
        let first = NetworkTestSource(closeGate: closeGate)
        let second = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: interceptingState(),
            openPlans: [.source(first), .source(second)]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })

        let staleStop = Task { @MainActor in
            await controller.stopTraffic()
        }
        #expect(await eventually { await first.closeCallCount() == 1 })

        await controller.activate(applicationID: "app.one")
        #expect(await eventually {
            let snapshot = await service.snapshot()
            return controller.presentationState == .intercepting
                && snapshot.openTrafficIDs.count == 2
        })

        await closeGate.open()
        await staleStop.value

        #expect(controller.presentationState == .intercepting)
        #expect(await service.snapshot().stopCalls == 0)
        await controller.deactivate()
        #expect(await second.closeCallCount() == 1)
    }

    @MainActor
    @Test("A retryable disconnect reconciles REST identity before reopening")
    func reconnectsAfterIdentityProbe() async {
        let first = NetworkTestSource()
        let second = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: interceptingState(),
            openPlans: [.source(first), .source(second)]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })

        await first.finish(throwing: TrailClientError(
            code: .daemonUnavailable,
            message: "Disconnected",
            retryable: true
        ))
        #expect(await eventually {
            let snapshot = await service.snapshot()
            return snapshot.openTrafficIDs.count == 2
                && controller.presentationState == .intercepting
        })
        #expect(await first.closeCallCount() == 1)
        await controller.deactivate()
        #expect(await second.closeCallCount() == 1)
    }

    @MainActor
    @Test("Daemon state off after disconnect never simulates recovery")
    func refusesReconnectWhenTrafficEnded() async {
        let first = NetworkTestSource()
        let second = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: interceptingState(),
            openPlans: [.source(first), .source(second)]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })

        await service.setState(offState())
        await first.finish(throwing: TrailClientError(
            code: .daemonUnavailable,
            message: "Daemon restarted",
            retryable: true
        ))

        #expect(await eventually { controller.presentationState == .ready })
        #expect(await service.snapshot().openTrafficIDs == ["traffic-1"])
    }

    @MainActor
    @Test("A proxy lost on the device turns the open tab to reattach, and back when it returns")
    func periodicVerificationFollowsTheDevice() async {
        let source = NetworkTestSource()
        let service = NetworkServiceSpy(state: interceptingState(), openPlans: [.source(source)])
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })

        await service.setState(reattachState())
        #expect(await eventually { controller.presentationState == .requiresRelaunch })
        #expect(await service.snapshot().stopCalls == 0)

        await service.setState(interceptingState())
        #expect(await eventually { controller.presentationState == .intercepting })
        await controller.deactivate()
    }

    @MainActor
    @Test("A cached reading of the previous traffic does not end the verification of a new one")
    func verificationIgnoresALingeringReading() async {
        let source = NetworkTestSource()
        let service = NetworkServiceSpy(state: interceptingState(), openPlans: [.source(source)])
        // A shared observation that lingered answers first with what it read before this traffic.
        await service.answerFirstObservationWith(previousTrafficState())
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })
        #expect(await eventually { await service.trafficFollowerCount() == 1 })

        // Still verifying: a proxy lost on the device reaches the tab.
        await service.setState(reattachState())
        #expect(await eventually { controller.presentationState == .requiresRelaunch })
        await controller.deactivate()
    }

    @MainActor
    @Test("Clear is local and keeps the active observer and traffic")
    func clearIsPresentationOnly() async {
        let source = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: interceptingState(),
            openPlans: [.source(source)]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        await source.yield(.event(sequence: 2, event: requestEvent("flow")))
        #expect(await eventually { controller.flows.count == 1 })

        await controller.clear()
        #expect(controller.flows.isEmpty)
        #expect(await service.snapshot().openTrafficIDs.count == 1)
        #expect(await service.snapshot().stopCalls == 0)

        await source.yield(.event(sequence: 3, event: requestEvent("after-clear")))
        #expect(await eventually { controller.flows.first?.id == "after-clear" })
        await controller.deactivate()
    }

    @MainActor
    @Test("App diagnostics wait for a manual start and stop when selection clears")
    func manualDiagnostics() async {
        var capability = readyNetworkCapability
        capability.supportsDebugInspection = true
        var state = interceptingState()
        state.source = .debug
        let service = NetworkServiceSpy(
            capability: capability,
            state: offState(),
            startState: state,
            openPlans: [.source(NetworkTestSource())]
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await service.startModes.isEmpty)
        #expect(controller.usesDebugSource)
        await controller.startTraffic()
        #expect(await service.startModes == [false])
        #expect(controller.trafficState?.source == .debug)
        await controller.activate(applicationID: nil)
        #expect(await service.snapshot().stopCalls == 1)
    }

    @MainActor
    @Test("Closing a workspace stops its own inspection and leaves an externally started inspection alone")
    func closingInspection() async {
        var capability = readyNetworkCapability
        capability.supportsDebugInspection = true
        var state = interceptingState()
        state.source = .debug
        for startedHere in [true, false] {
            let service = NetworkServiceSpy(
                capability: capability,
                state: startedHere ? offState() : state,
                startState: state,
                openPlans: [.source(NetworkTestSource())]
            )
            let controller = makeController(service: service)
            await controller.activate(applicationID: "app.one")
            if startedHere { await controller.startTraffic() }
            await controller.stop()
            #expect(await service.snapshot().stopCalls == (startedHere ? 1 : 0))
        }
    }

    @MainActor
    @Test("A React Native app with Metro starts JavaScript traffic on its own, without relaunch")
    func reactNativeStartsOnItsOwn() async {
        let source = NetworkTestSource()
        let service = NetworkServiceSpy(
            state: offState(),
            startState: javaScriptState(),
            reactNative: connectedReactNative,
            openPlans: [.source(source)]
        )
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.one")

        #expect(await eventually { controller.presentationState == .intercepting })
        #expect(controller.usesJavaScriptSource)
        #expect(controller.trafficState?.source == .javascript)
        #expect(await service.startModes == [true])
        #expect(controller.trafficState?.inspectorEndpoint == "127.0.0.1:8081")
        let snapshot = await service.snapshot()
        #expect(snapshot.startApplications == ["app.one"])
        #expect(snapshot.relaunchCalls == 0)
        await controller.deactivate()
    }

    @MainActor
    @Test("Picking another React Native app ends the previous app's JavaScript traffic instead of a conflict")
    func anotherAppReplacesJavaScriptTraffic() async {
        let nextApp = javaScriptState(applicationID: "app.two")
        let service = NetworkServiceSpy(
            state: javaScriptState(),
            startState: nextApp,
            reactNative: connectedReactNative,
            openPlans: [.source(NetworkTestSource())]
        )
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.two")

        #expect(await eventually { controller.presentationState == .intercepting })
        let snapshot = await service.snapshot()
        #expect(snapshot.stopCalls == 1)
        #expect(snapshot.startApplications == ["app.two"])
        await controller.deactivate()
    }

    @MainActor
    @Test("Without Metro nothing starts on its own and the proxy screen stays")
    func nativeAppKeepsProxyScreen() async {
        let service = NetworkServiceSpy(state: offState())
        let controller = makeController(service: service)

        await controller.activate(applicationID: "app.one")

        #expect(controller.presentationState == .ready)
        #expect(!controller.usesJavaScriptSource)
        #expect(await service.snapshot().startApplications.isEmpty)
        await controller.deactivate()
    }

    @MainActor
    @Test("An app another debugger took stays on the JavaScript source, waits, and Reconnect reads it again")
    func displacedWaitsForReconnect() async {
        let service = NetworkServiceSpy(
            reactNative: DesktopReactNativeStatus(state: .displaced, metro: "127.0.0.1:8082", reactNativeVersion: nil)
        )
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(controller.usesJavaScriptSource, "never the proxy for an app read through Metro")
        #expect(controller.presentationState == .idle)
        #expect(await service.snapshot().startApplications.isEmpty, "Trail does not take the app back on its own")

        let reactNative = ReactNativeController(deviceID: "ios:one", service: service)
        let observation = Task { await reactNative.observe(applicationID: "app.one") }
        #expect(await eventually { reactNative.status?.isDisplaced == true })
        #expect(reactNative.isReactNativeApp, "Components stays, to say why and offer Reconnect")
        #expect(await reactNative.reconnect())
        #expect(await service.reconnectCount() == 1)
        #expect(reactNative.status?.isConnected == true)
        observation.cancel()
        await observation.value

        await controller.retry()
        #expect(await service.snapshot().startApplications == ["app.one"])
        await controller.deactivate()
    }

    @MainActor
    @Test("Info shows React Native only once Metro lists the app")
    func reactNativeInfo() async {
        let connected = ReactNativeController(
            deviceID: "ios:one",
            service: NetworkServiceSpy(reactNative: connectedReactNative)
        )
        let observation = Task { await connected.observe(applicationID: "app.one") }
        #expect(await eventually { connected.isReactNativeApp })
        #expect(connected.status?.metro == "127.0.0.1:8081")
        observation.cancel()
        await observation.value

        for state in [DesktopReactNativeStatus.State.noMetro, .targetNotFound] {
            let native = ReactNativeController(
                deviceID: "ios:one",
                service: NetworkServiceSpy(
                    reactNative: DesktopReactNativeStatus(state: state, metro: nil, reactNativeVersion: nil)
                )
            )
            let task = Task { await native.observe(applicationID: "app.one") }
            #expect(await eventually { native.status != nil })
            #expect(!native.isReactNativeApp)
            task.cancel()
            await task.value
        }
    }

    @MainActor
    @Test("Only an intercepting proxy traffic can be degraded")
    func conditionAvailability() {
        var instance = interceptingState()
        instance.source = .instance
        #expect(NetworkConditionAvailability(
            trafficState: instance, usesJavaScriptSource: false
        ).trafficID == nil)
        let app = NetworkConditionAvailability(
            trafficState: instance, usesJavaScriptSource: false, supportsAppConnectivity: true
        )
        #expect(app.isAppConnectivity)
        #expect(app.trafficID == "traffic-1")
        #expect(!NetworkConditionAvailability(
            trafficState: interceptingState(), usesJavaScriptSource: false, supportsAppConnectivity: true
        ).isAppConnectivity)
        #expect(!NetworkConditionAvailability(
            trafficState: offState(), usesJavaScriptSource: false, supportsAppConnectivity: true
        ).isAppConnectivity)
        var javascript = interceptingState()
        javascript.source = .javascript
        var starting = interceptingState()
        starting = DesktopNetworkTrafficState(
            deviceID: starting.deviceID, lifecycle: .starting, trafficID: starting.trafficID,
            applicationID: starting.applicationID, sessionID: starting.sessionID,
            generation: starting.generation, proxy: starting.proxy, mechanism: starting.mechanism,
            caInstalled: starting.caInstalled, requiresRelaunch: starting.requiresRelaunch,
            verified: starting.verified, openConnectionCount: 0, reason: nil
        )

        #expect(NetworkConditionAvailability(trafficState: interceptingState(), usesJavaScriptSource: false)
            == .available(trafficID: "traffic-1"))
        #expect(NetworkConditionAvailability(trafficState: offState(), usesJavaScriptSource: false)
            == .requiresProxyCapture)
        #expect(NetworkConditionAvailability(trafficState: nil, usesJavaScriptSource: false)
            == .requiresProxyCapture)
        #expect(NetworkConditionAvailability(trafficState: starting, usesJavaScriptSource: false)
            == .requiresProxyCapture)
        #expect(NetworkConditionAvailability(trafficState: javascript, usesJavaScriptSource: true)
            == .javascriptSource)
        // Metro reachable but nothing started yet: still the observing source, never the proxy.
        #expect(NetworkConditionAvailability(trafficState: offState(), usesJavaScriptSource: true)
            == .javascriptSource)
    }

    @MainActor
    @Test("The condition reads, applies presets and custom shaping, and clears through the daemon")
    func conditionRoundTrip() async throws {
        let service = NetworkServiceSpy(state: interceptingState(), openPlans: [.source(NetworkTestSource())])
        let controller = makeController(service: service)
        await controller.activate(applicationID: "app.one")
        #expect(await eventually { controller.presentationState == .intercepting })
        let availability = controller.conditionAvailability
        #expect(availability == .available(trafficID: "traffic-1"))

        let condition = controller.networkCondition
        await condition.follow(trafficID: availability.trafficID)
        #expect(condition.condition == .unlimited)

        await condition.apply(profile: .threeG)
        #expect(condition.condition == (try NetworkCondition.preset(.threeG)))

        let custom = try NetworkCondition(
            profile: .custom, downKbps: 800, upKbps: 200, latencyMilliseconds: 120, loss: 0.05
        )
        await condition.apply(custom)
        #expect(condition.condition == custom)

        // "No limit" is the daemon's clear, as `trail network condition clear`.
        await condition.apply(profile: .unlimited)
        #expect(condition.condition == .unlimited)
        #expect(condition.isPending == false)
        #expect(condition.error == nil)

        #expect(await service.conditionCallLog() == [
            .read("traffic-1"),
            .apply("traffic-1", try NetworkCondition.preset(.threeG)),
            .apply("traffic-1", custom),
            .clear("traffic-1"),
        ])
        await controller.deactivate()
    }

    @MainActor
    @Test("A refused change keeps the daemon's last condition and reports the error")
    func conditionFailureKeepsLastState() async throws {
        let service = NetworkServiceSpy(state: interceptingState())
        let condition = NetworkConditionController(deviceID: "ios:one", service: service)
        await condition.follow(trafficID: "traffic-1")
        await service.failConditionChanges(with: .retryable)

        await condition.apply(profile: .edge)

        #expect(condition.condition == .unlimited)
        #expect(condition.error != nil)
        #expect(condition.isPending == false)
    }

    @MainActor
    @Test("Without a proxy traffic nothing is read and the last traffic's condition is dropped")
    func conditionWithoutTraffic() async {
        let service = NetworkServiceSpy(state: interceptingState())
        let condition = NetworkConditionController(deviceID: "ios:one", service: service)
        await condition.follow(trafficID: "traffic-1")
        await condition.apply(profile: .offline)
        #expect(condition.condition?.offline == true)

        await condition.follow(trafficID: nil)
        #expect(condition.condition == nil)
        #expect(condition.trafficID == nil)
        // A change with no traffic is a no-op, never a call without identity.
        await condition.apply(profile: .wifi)
        #expect(await service.conditionCallLog().count == 2)
    }

    @Test("The custom sheet reads numbers in the user's locale and loss as a percentage")
    func customDraft() throws {
        let brazil = Locale(identifier: "pt_BR")
        let draft = NetworkConditionCustomDraft(down: "1.500", up: "200", latency: "120", lossPercent: "2,5", locale: brazil)
        #expect(draft.condition == (try NetworkCondition(
            profile: .custom, downKbps: 1_500, upKbps: 200, latencyMilliseconds: 120, loss: 0.025
        )))
        let english = NetworkConditionCustomDraft(down: "1,500", up: "0", latency: "0", lossPercent: "0", locale: Locale(identifier: "en_US"))
        #expect(english.condition?.downKbps == 1_500)

        // Out of the contract's limits or not a number: nothing to apply.
        #expect(NetworkConditionCustomDraft(down: "x", up: "0", latency: "0", lossPercent: "0", locale: brazil).condition == nil)
        #expect(NetworkConditionCustomDraft(down: "0", up: "0", latency: "0", lossPercent: "150", locale: brazil).condition == nil)

        // Seeded from the current condition, round trip.
        let seeded = NetworkConditionCustomDraft(seed: try NetworkCondition.preset(.threeG), locale: brazil)
        #expect(seeded.down == "1.500")
        #expect(seeded.condition?.latencyMilliseconds == 200)
    }

    @MainActor
    private func makeController(service: NetworkServiceSpy) -> NetworkController {
        NetworkController(
            deviceID: "ios:one",
            platform: .iOS,
            service: service,
            maximumReconnectCount: 3,
            maximumStatePollCount: 4,
            pollInterval: .milliseconds(1),
            scheduler: DesktopNetworkScheduler(sleep: { _ in await Task.yield() })
        )
    }
}

private actor NetworkServiceSpy: DesktopNetworkServicing {
    struct Snapshot: Sendable {
        let capabilityCalls: Int
        let stateCalls: Int
        let startApplications: [String]
        let stopCalls: Int
        let relaunchCalls: Int
        let openTrafficIDs: [String]
    }

    enum OpenPlan: Sendable {
        case source(NetworkTestSource)
        case failure(NetworkTestError)
    }

    private let capability: DesktopNetworkCapability
    private var currentState: DesktopNetworkTrafficState
    private let configuredStartState: DesktopNetworkTrafficState
    private let configuredStopState: DesktopNetworkTrafficState
    private let afterRelaunchState: DesktopNetworkTrafficState?
    private var reactNative: DesktopReactNativeStatus
    private var openPlans: [OpenPlan]
    private var capabilityCalls = 0
    private var stateCalls = 0
    private var startApplications: [String] = []
    private var stopCalls = 0
    private var relaunchCalls = 0
    private var openTrafficIDs: [String] = []

    init(
        capability: DesktopNetworkCapability = readyNetworkCapability,
        state: DesktopNetworkTrafficState = offState(),
        startState: DesktopNetworkTrafficState = interceptingState(),
        stopState: DesktopNetworkTrafficState = offState(),
        afterRelaunchState: DesktopNetworkTrafficState? = nil,
        reactNative: DesktopReactNativeStatus = DesktopReactNativeStatus(state: .noMetro, metro: nil, reactNativeVersion: nil),
        openPlans: [OpenPlan] = []
    ) {
        self.reactNative = reactNative
        self.capability = capability
        currentState = state
        configuredStartState = startState
        configuredStopState = stopState
        self.afterRelaunchState = afterRelaunchState
        self.openPlans = openPlans
    }

    func networkCapability(deviceID _: String) async throws -> DesktopNetworkCapability {
        capabilityCalls += 1
        return capability
    }

    func reactNativeStatus(deviceID _: String, applicationID _: String) async throws -> DesktopReactNativeStatus {
        reactNative
    }

    private var reconnectCalls = 0

    func reconnectCount() -> Int { reconnectCalls }

    func reconnectReactNative(deviceID _: String, applicationID _: String) async throws -> DesktopReactNativeStatus {
        reconnectCalls += 1
        reactNative = connectedReactNative
        return reactNative
    }

    func networkTrafficState(deviceID _: String) async throws -> DesktopNetworkTrafficState {
        stateCalls += 1
        return currentState
    }

    private(set) var startModes: [Bool] = []
    private var refusesInspection = false
    func refuseNextInspection() { refusesInspection = true }

    private var refusesMetro = false
    func refuseMetro() { refusesMetro = true }

    func startNetworkTraffic(
        deviceID _: String,
        applicationID: String,
        trafficID _: String?,
        javascriptOnly: Bool
    ) async throws -> DesktopNetworkTrafficState {
        startModes.append(javascriptOnly)
        if refusesInspection {
            refusesInspection = false
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "Debugger in use",
                retryable: true,
                details: [.init(key: "reason", value: "android_debugger_unavailable")]
            )
        }
        if javascriptOnly && refusesMetro { throw NetworkTestError.retryable }
        startApplications.append(applicationID)
        currentState = configuredStartState
        return currentState
    }

    func stopNetworkTraffic(deviceID _: String) async throws -> DesktopNetworkTrafficState {
        stopCalls += 1
        currentState = configuredStopState
        return currentState
    }

    func relaunchAndAttachNetwork(
        deviceID _: String,
        applicationID _: String
    ) async throws -> DesktopNetworkTrafficState {
        relaunchCalls += 1
        if let afterRelaunchState { currentState = afterRelaunchState }
        return currentState
    }

    func openNetworkEvents(
        deviceID _: String,
        trafficID: String
    ) async throws -> DesktopNetworkEventSubscription {
        openTrafficIDs.append(trafficID)
        guard !openPlans.isEmpty else { throw NetworkTestError.retryable }
        switch openPlans.removeFirst() {
        case let .source(source):
            return source.subscription(trafficID: trafficID)
        case let .failure(error):
            throw error
        }
    }

    func setState(_ state: DesktopNetworkTrafficState) {
        currentState = state
        for follower in trafficFollowers.values {
            follower.yield(.value(.success(state)))
        }
    }

    private var trafficFollowers: [UUID: AsyncThrowingStream<
        DesktopObserved<Result<DesktopNetworkTrafficState, any Error>>, any Error
    >.Continuation] = [:]

    /// Like the daemon's topic: the current state on subscribing, then every change `setState`
    /// makes. Never counts as a state read.
    func observeNetworkTraffic(
        deviceID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopNetworkTrafficState, any Error>>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopNetworkTrafficState, any Error>>, any Error
        >.makeStream()
        let id = UUID()
        trafficFollowers[id] = continuation
        continuation.onTermination = { _ in
            Task { await self.removeTrafficFollower(id) }
        }
        if let lingering = lingeringFirstReading {
            lingeringFirstReading = nil
            continuation.yield(.value(.success(lingering)))
        }
        continuation.yield(.value(.success(currentState)))
        return stream
    }

    private var lingeringFirstReading: DesktopNetworkTrafficState?

    /// The next observation first answers `state` (a lingering shared observation's cached
    /// reading), then the current one.
    func answerFirstObservationWith(_ state: DesktopNetworkTrafficState) {
        lingeringFirstReading = state
    }

    func trafficFollowerCount() -> Int { trafficFollowers.count }

    private func removeTrafficFollower(_ id: UUID) {
        trafficFollowers[id] = nil
    }

    enum ConditionCall: Hashable, Sendable {
        case read(String)
        case apply(String, NetworkCondition)
        case clear(String)
    }

    private var condition = NetworkCondition.unlimited
    private var conditionCalls: [ConditionCall] = []
    private var conditionFailure: NetworkTestError?

    func conditionCallLog() -> [ConditionCall] { conditionCalls }

    func failConditionChanges(with error: NetworkTestError?) { conditionFailure = error }

    func networkCondition(trafficID: String) async throws -> NetworkCondition {
        conditionCalls.append(.read(trafficID))
        return condition
    }

    func applyNetworkCondition(trafficID: String, condition: NetworkCondition) async throws -> NetworkCondition {
        conditionCalls.append(.apply(trafficID, condition))
        if let conditionFailure { throw conditionFailure }
        self.condition = condition
        return condition
    }

    func clearNetworkCondition(trafficID: String) async throws -> NetworkCondition {
        conditionCalls.append(.clear(trafficID))
        if let conditionFailure { throw conditionFailure }
        condition = .unlimited
        return condition
    }

    func snapshot() -> Snapshot {
        Snapshot(
            capabilityCalls: capabilityCalls,
            stateCalls: stateCalls,
            startApplications: startApplications,
            stopCalls: stopCalls,
            relaunchCalls: relaunchCalls,
            openTrafficIDs: openTrafficIDs
        )
    }
}

private enum NetworkTestError: Error, Sendable {
    case retryable
}

private actor NetworkTestSource {
    private let continuation: AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>.Continuation
    private let closeGate: NetworkTestGate?
    nonisolated let events: AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>
    private var closeCalls = 0
    private var isClosed = false

    init(closeGate: NetworkTestGate? = nil) {
        let pair = AsyncThrowingStream<DesktopNetworkStreamEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(256)
        )
        events = pair.stream
        continuation = pair.continuation
        self.closeGate = closeGate
    }

    func yield(_ event: DesktopNetworkStreamEvent) {
        continuation.yield(event)
    }

    func finish(throwing error: (any Error)? = nil) {
        continuation.finish(throwing: error)
    }

    func close() async {
        if !isClosed {
            isClosed = true
            closeCalls += 1
            continuation.finish()
        }
        if let closeGate { await closeGate.wait() }
    }

    func closeCallCount() -> Int { closeCalls }

    nonisolated func subscription(trafficID: String) -> DesktopNetworkEventSubscription {
        DesktopNetworkEventSubscription(
            streamID: UUID().uuidString,
            deviceID: "ios:one",
            sessionID: "session",
            generation: 1,
            trafficID: trafficID,
            events: events,
            close: { await self.close() }
        )
    }
}

private actor NetworkTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        for waiter in pending { waiter.resume() }
    }
}

private let readyOperation = DesktopToolOperationAvailability(status: .ready, diagnostic: nil)
private let readyNetworkCapability = DesktopNetworkCapability(
    configure: readyOperation,
    probe: readyOperation,
    clear: readyOperation
)

private func offState() -> DesktopNetworkTrafficState {
    DesktopNetworkTrafficState(
        deviceID: "ios:one",
        lifecycle: .off,
        trafficID: nil,
        applicationID: nil,
        sessionID: nil,
        generation: nil,
        proxy: nil,
        mechanism: nil,
        caInstalled: nil,
        requiresRelaunch: nil,
        verified: nil,
        openConnectionCount: 0,
        reason: nil
    )
}

private func debugState(
    lifecycle: DesktopNetworkTrafficLifecycle = .intercepting,
    trafficID: String = "traffic-1"
) -> DesktopNetworkTrafficState {
    DesktopNetworkTrafficState(
        deviceID: "ios:one",
        lifecycle: lifecycle,
        trafficID: trafficID,
        applicationID: "app.one",
        sessionID: "session",
        generation: 1,
        proxy: nil,
        mechanism: "android-jdwp-http-url-connection",
        caInstalled: nil,
        requiresRelaunch: false,
        verified: false,
        openConnectionCount: 0,
        reason: lifecycle == .failed ? "android-debugger-disconnected" : nil,
        source: .debug
    )
}

private func interceptingState(applicationID: String = "app.one") -> DesktopNetworkTrafficState {
    DesktopNetworkTrafficState(
        deviceID: "ios:one",
        lifecycle: .intercepting,
        trafficID: "traffic-1",
        applicationID: applicationID,
        sessionID: "session",
        generation: 1,
        proxy: "127.0.0.1:1234",
        mechanism: "hooks",
        caInstalled: true,
        requiresRelaunch: false,
        verified: true,
        openConnectionCount: 0,
        reason: nil
    )
}

/// The traffic this device had before the current one, as a lingering observation cached it.
private func previousTrafficState() -> DesktopNetworkTrafficState {
    DesktopNetworkTrafficState(
        deviceID: "ios:one",
        lifecycle: .intercepting,
        trafficID: "traffic-0",
        applicationID: "app.one",
        sessionID: "session",
        generation: 1,
        proxy: "127.0.0.1:1234",
        mechanism: "hooks",
        caInstalled: true,
        requiresRelaunch: false,
        verified: true,
        openConnectionCount: 0,
        reason: nil
    )
}

private let connectedReactNative = DesktopReactNativeStatus(
    state: .connected, metro: "127.0.0.1:8081", reactNativeVersion: "0.86.0"
)

private func javaScriptState(applicationID: String = "app.one") -> DesktopNetworkTrafficState {
    var state = interceptingState(applicationID: applicationID)
    state.source = .javascript
    state.inspectorEndpoint = "127.0.0.1:8081"
    state.reactNativeVersion = "0.86.0"
    return state
}

private func reattachState() -> DesktopNetworkTrafficState {
    DesktopNetworkTrafficState(
        deviceID: "ios:one",
        lifecycle: .reattachRequired,
        trafficID: "traffic-1",
        applicationID: "app.one",
        sessionID: "session",
        generation: 1,
        proxy: "127.0.0.1:1234",
        mechanism: "hooks",
        caInstalled: true,
        requiresRelaunch: true,
        verified: false,
        openConnectionCount: 0,
        reason: "network-app-relaunch-required"
    )
}

private func requestEvent(_ flowID: String) -> DesktopNetworkEvent {
    .request(
        flowID: flowID,
        observedAt: "now",
        monotonicNanoseconds: nil,
        method: "GET",
        url: "https://example.com/",
        headers: [:],
        body: nil
    )
}

@MainActor
private func eventually(
    attempts: Int = 20_000,
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        await Task.yield()
    }
    return false
}
