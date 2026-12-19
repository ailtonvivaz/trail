import Testing
@testable import TrailClient

@Suite("TrailClient error guidance")
struct TrailClientErrorGuidanceTests {
    @Test("each surface names the next step in its own vocabulary", arguments: [
        (TrailClientErrorCode.inputUnsupported, "list_capabilities", "trail tools"),
        (TrailClientErrorCode.targetNotActionable, "snapshot", "trail snapshot"),
        (TrailClientErrorCode.deviceNotReady, "start_device", "trail devices start"),
        (TrailClientErrorCode.deviceAmbiguous, "its deviceId", "--device"),
    ])
    func surfaces(code: TrailClientErrorCode, mcp: String, cli: String) {
        let error = TrailClientError(code: code, message: "raw")
        #expect(error.guidance(for: .mcp)?.contains(mcp) == true)
        #expect(error.guidance(for: .cli)?.contains(cli) == true)
        #expect(error.guidance(for: .cli)?.contains("trail_") == false)
    }

    @Test("the reason detail picks the guidance and the daemon text never leaks")
    func reasons() {
        let locked = TrailClientError(
            code: .deviceNotReady,
            message: "Daemon text.",
            details: [.init(key: "reason", value: "device_locked")]
        )
        #expect(locked.guidance(for: .cli)?.contains("trail guide recovery") == true)
        #expect(locked.guidance(for: .mcp)?.contains("skill://trail/references/recovery.md") == true)
        #expect(locked.guidance(for: .cli)?.contains("Daemon text") == false)
        #expect(locked.guidance(for: .cli)?.contains("Never request, enter or store the PIN") == true)

        let unlocking = TrailClientError(
            code: .deviceNotReady,
            message: "x",
            details: [.init(key: "reason", value: "device_unlocking")]
        )
        #expect(unlocking.guidance(for: .cli) == "The device was just unlocked and Trail is still "
            + "preparing it. Retry this command in a few seconds.")
        #expect(unlocking.guidance(for: .mcp)?.contains("Retry this tool") == true)
    }

    @Test("a Runner that still fails after its reinstall says what to do, not the loop's generic text", arguments: [
        (TrailClientErrorCode.runnerUnavailable, "runner_not_starting", "still does not start"),
        (TrailClientErrorCode.runnerIncompatible, "runner_still_incompatible", "another Trail's build"),
        (TrailClientErrorCode.runnerInstallFailed, "runner_install_refused", "refused to install Trail Helper"),
    ])
    func runnerReasons(code: TrailClientErrorCode, reason: String, says: String) {
        let direct = TrailClientError(code: code, message: "Daemon text.", details: [.init(key: "reason", value: reason)])
        let use = TrailClientError(code: code, message: "Daemon text.", details: [
            .init(key: "reason", value: "use_failed"),
            .init(key: "failureReason", value: reason),
        ])
        for error in [direct, use] {
            let cli = error.guidance(for: .cli)
            #expect(cli?.contains(says) == true)
            #expect(cli?.contains("app.vivaz.trail.runner") == true)
            #expect(cli?.hasSuffix("retry this command.") == true)
            #expect(error.guidance(for: .mcp)?.hasSuffix("retry this tool.") == true)
            #expect((cli?.utf8.count ?? 0) < 300)
        }
    }

    @Test("a Wi-Fi failure's diagnostic picks the guidance in each surface's own vocabulary")
    func wirelessDiagnostics() {
        func error(_ diagnostic: String) -> TrailClientError {
            TrailClientError(
                code: .hostTransportUnavailable,
                message: "Daemon text.",
                details: [.init(key: "diagnostic", value: diagnostic)]
            )
        }
        let denied = error("adb_local_network_denied")
        #expect(denied.guidance(for: .cli)?.contains("Local Network") == true)
        #expect(denied.guidance(for: .cli)?.contains("adb kill-server") == true)
        #expect(denied.guidance(for: .cli)?.contains("Daemon text") == false)

        let cable = error("wireless_needs_cable")
        #expect(cable.guidance(for: .mcp)?.contains("wifi_on_device") == true)
        #expect(cable.guidance(for: .cli)?.contains("trail devices wifi") == true)

        for diagnostic in ["wireless_route_timeout", "wireless_enable_failed", "wireless_invalid_address"] {
            #expect(error(diagnostic).guidance(for: .mcp)?.contains("connect_device") == true, "\(diagnostic)")
            #expect(error(diagnostic).guidance(for: .cli)?.contains("trail devices connect <ip:port>") == true)
            #expect(error(diagnostic).guidance(for: .cli)?.contains("trail_") == false)
        }
        #expect(error("pairing_rejected").guidance(for: .cli) == nil)
    }

    @Test("a timeout before the action was sent says repeating it is safe")
    func timeoutBeforeDispatch() {
        let notSent = TrailClientError(
            code: .timeout,
            message: "Daemon text.",
            details: [.init(key: "reason", value: "action_not_dispatched")]
        )
        #expect(notSent.guidance(for: .cli)?.contains("nothing was sent") == true)
        #expect(notSent.guidance(for: .cli)?.contains("Do not repeat") == false)
        #expect(notSent.guidance(for: .mcp)?.contains("repeating this tool is safe") == true)
        let unknown = TrailClientError(code: .timeout, message: "Daemon text.")
        #expect(unknown.guidance(for: .cli)?.contains("Do not repeat an action with an uncertain outcome") == true)
    }

    @Test("a capability a physical device lacks says why on MCP too, and not to retry")
    func physicalUnsupported() {
        func error(_ capability: String) -> TrailClientError {
            TrailClientError(
                code: .capabilityUnavailable,
                message: "x",
                details: [
                    .init(key: "reason", value: "physical_unsupported"),
                    .init(key: "capability", value: capability),
                ]
            )
        }
        let network = error("network").guidance(for: .mcp)
        #expect(network?.contains("HTTPS") == true)
        #expect(network?.contains("Emulator") == true)
        #expect(network?.contains("Do not retry this tool") == true)
        #expect(error("camera").guidance(for: .cli)?.contains("(camera)") == true)
    }

    @Test("a screen reader cursor move a physical device refuses points at next/previous, not at a simulator")
    func physicalScreenReaderCursorMove() {
        let error = TrailClientError(
            code: .capabilityUnavailable,
            message: "x",
            details: [
                .init(key: "reason", value: "physical_unsupported"),
                .init(key: "capability", value: "screenReader"),
                .init(key: "operation", value: "cursor.move"),
            ]
        )
        let text = error.guidance(for: .cli)
        #expect(text?.contains("next, previous, first or last") == true)
        #expect(text?.contains("simulator") == false)
    }

    @Test("a scroll that ran out says why and what to do (J3)")
    func scrollFailures() {
        let container = TrailClientError(code: .scrollContainerNotFound, message: "x")
        #expect(container.guidance(for: .mcp)?.contains("within") == true)
        let end = TrailClientError(
            code: .targetNotFound,
            message: "x",
            details: [.init(key: "reason", value: "end_of_list")]
        )
        #expect(end.guidance(for: .cli)?.contains("not in this list") == true)
        let limit = TrailClientError(
            code: .targetNotFound,
            message: "x",
            details: [.init(key: "reason", value: "max_swipes")]
        )
        #expect(limit.guidance(for: .mcp)?.contains("maxSwipes") == true)
        #expect(TrailClientError(code: .targetNotFound, message: "x").guidance(for: .mcp)?.contains("matches") == true)
    }

    @Test("An unconfirmed export points to the host's files on both surfaces")
    func exportTimeout() {
        let error = TrailClientError(
            code: .timeout,
            message: "Raw transport error.",
            details: [.init(key: "reason", value: "capture_export_timeout")]
        )
        let guidance = "The export may still be running. On the Mac running Trail, check "
            + "capture-exports/<capture ID> in Trail's data folder for a completed file before starting another export."
        #expect(error.guidance(for: .cli) == guidance)
        #expect(error.guidance(for: .mcp) == guidance)
    }

    @Test("the loop's errors each have their own short guidance on both surfaces", arguments: [
        TrailClientErrorCode.targetNotFound, .targetAmbiguous, .runnerUnavailable,
        .timeout, .actionOutcomeUnknown, .daemonUnavailable,
    ])
    func loopErrors(code: TrailClientErrorCode) {
        let error = TrailClientError(code: code, message: "Daemon text.")
        var texts: [String] = []
        for surface in [TrailClientErrorGuidance.Surface.mcp, .cli] {
            let text = error.guidance(for: surface)
            #expect(text != nil)
            #expect((text?.utf8.count ?? 999) <= 300, "\(code) \(text ?? "")")
            #expect(text?.contains("Daemon text") == false)
            #expect(text?.contains("could not complete") == false)
            texts.append(text ?? "")
        }
        #expect(texts[1].contains("trail_") == false)
    }

    @Test("the loop's errors are distinct from one another")
    func loopErrorsDistinct() {
        let codes: [TrailClientErrorCode] = [
            .targetNotFound, .targetAmbiguous, .runnerUnavailable, .timeout, .actionOutcomeUnknown,
            .daemonUnavailable,
        ]
        let texts = codes.compactMap { TrailClientError(code: $0, message: "x").guidance(for: .mcp) }
        #expect(Set(texts).count == codes.count)
    }

    @Test("an app in front is named on both surfaces; with none known the message names no id")
    func foregroundApplication() throws {
        let known = TrailClientError(
            code: .applicationNotForeground,
            message: "Daemon text.",
            details: [.init(key: "foregroundApplicationId", value: "com.other.app")]
        )
        let unknown = TrailClientError(code: .applicationNotForeground, message: "Daemon text.")
        for surface in [TrailClientErrorGuidance.Surface.mcp, .cli] {
            let named = try #require(known.guidance(for: surface))
            #expect(named.contains("com.other.app is in front"))
            #expect(named.utf8.count <= 300)
            let blind = try #require(unknown.guidance(for: surface))
            #expect(!blind.contains("com."))
            #expect(blind.utf8.count <= 300)
            #expect(!blind.contains("Daemon text"))
        }
        #expect(try #require(known.guidance(for: .mcp)).contains("launch_app (operation activate)"))
        #expect(try #require(known.guidance(for: .cli)).contains("trail app activate"))
        #expect(try #require(known.guidance(for: .cli)).contains("trail_") == false)
    }

    @Test("a known cause or an unknown reason keeps the generic answer")
    func generic() {
        #expect(TrailClientError(code: .targetNotActionable, message: "x", causes: [.runnerUnavailable])
            .guidance(for: .cli) == nil)
        #expect(TrailClientError(
            code: .deviceNotReady,
            message: "x",
            details: [.init(key: "reason", value: "other")]
        ).guidance(for: .mcp) == nil)
    }
}
