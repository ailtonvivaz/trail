import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop device presentation")
struct DesktopDevicePresentationTests {
    @Test("Family artwork follows the device name and platform")
    func familyArtwork() {
        #expect(device(name: "iPhone 17 Pro").artworkSymbol == "trail.iphone")
        #expect(device(name: "iPhone Duo").artworkSymbol == "trail.duo-closed")
        #expect(device(name: "iPad Pro 13-inch (M5)").artworkSymbol == "trail.tablet")
        #expect(device(name: "Apple Watch Ultra 3").artworkSymbol == "applewatch")
        #expect(device(name: "Apple TV 4K").artworkSymbol == "appletv")
        #expect(device(name: "Apple Vision Pro").artworkSymbol == "visionpro")
        #expect(device(platform: .android, name: "Pixel 9").artworkSymbol == "trail.android-phone")
        #expect(device(platform: .android, name: "Pixel Fold", hardwareModel: "pixel_9_pro_fold").artworkSymbol == "trail.fold-closed")
    }

    @Test("The hardware model decides the family; the name only when the model is unknown")
    func familyFromHardwareModel() {
        let duo = "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"
        #expect(device(name: "My phone", hardwareModel: duo).family == .foldable)
        #expect(device(name: "Fold test", hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro").family == .phone)
        #expect(device(name: "x", hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5").family == .tablet)
        #expect(device(name: "x", hardwareModel: "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Ultra-3-49mm").family == .watch)
        #expect(device(platform: .android, name: "Trail_Fold_Study", hardwareModel: "pixel_9_pro_fold").family == .foldable)
        #expect(device(platform: .android, name: "Big fold", hardwareModel: "resizable").family == .phone)
        #expect(device(platform: .android, name: "x", hardwareModel: "pixel_tablet").family == .tablet)
        #expect(device(platform: .android, name: "x", hardwareModel: "wearos_large_round").family == .watch)
        #expect(device(platform: .android, name: "x", hardwareModel: "tv_1080p").family == .tv)
        #expect(device(name: "iPad mini", hardwareModel: "com.apple.CoreSimulator.SimDeviceType.Unknown").family == .tablet)
    }

    @Test("The trailing version keeps only the OS version, even for device-specific runtimes")
    func runtimeVersion() {
        #expect(device(runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2").runtimeVersion == "27.2")
        #expect(device(runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4").runtimeVersion == "27.2")
        #expect(device(platform: .android, runtime: "Android 16").runtimeVersion == "16")
        #expect(device(runtime: "custom").runtimeVersion == "custom")
        #expect(device(runtime: nil).runtimeVersion == nil)
    }

    @Test("Only a disconnected physical device and a virtual one without runtime are unavailable")
    func availability() {
        #expect(device(state: .stopped).isAvailable)
        #expect(device(state: .unknown).isAvailable)
        #expect(!device(state: .unavailable).isAvailable)
        #expect(device(state: .unavailable, physical: true, presence: .connected, diagnosticCode: "locked").isAvailable)
        #expect(!device(state: .unavailable, physical: true, presence: .disconnected).isAvailable)
        #expect(device(state: .started, physical: true, presence: .connected).isAvailable)
    }

    @Test("The display state falls back to the older fields in the daemon's precedence")
    func displayStateFallback() {
        #expect(device(state: .started).displayState == .on)
        #expect(device(state: .stopped).displayState == .off)
        #expect(device(state: .transitioning).displayState == .starting)
        #expect(device(state: .unavailable).displayState == .needsAttention)
        #expect(device(state: .started, physical: true, presence: .connected).displayState == .connected)
        #expect(device(state: .unavailable, physical: true, presence: .disconnected).displayState == .disconnected)
        #expect(device(state: .started, physical: true, presence: .connected, diagnosticCode: "locked").displayState == .needsAttention)
        #expect(device(state: .started, physical: true, presence: .connected, holder: Self.holder).displayState == .inUseByOtherTrail)
        // Disconnected wins over a holder; the daemon's own word wins over the fallback.
        #expect(device(state: .unavailable, physical: true, presence: .disconnected, holder: Self.holder).displayState == .disconnected)
        var reported = device(state: .started)
        reported.reportedDisplayState = .stopping
        #expect(reported.displayState == .stopping)
    }

    @Test("Tiers: this Trail is on it, free or held by another Trail or attention, virtual off, disconnected")
    func tiers() {
        #expect(device(state: .started).listTier == 0)
        #expect(device(state: .started, physical: true, presence: .connected, usage: usage(.inUse)).listTier == 0)
        #expect(device(state: .started, physical: true, presence: .connected, usage: usage(.opening)).listTier == 0)
        #expect(device(state: .started, physical: true, presence: .connected, usage: usage(.failed)).listTier == 0)
        #expect(device(state: .started, physical: true, presence: .connected).listTier == 1)
        #expect(device(state: .started, physical: true, presence: .connected, holder: Self.holder).listTier == 1)
        #expect(device(state: .started, physical: true, presence: .connected, diagnosticCode: "locked").listTier == 1)
        #expect(device(state: .stopped).listTier == 2)
        #expect(device(state: .transitioning).listTier == 2)
        #expect(device(state: .unavailable, physical: true, presence: .disconnected).listTier == 3)
        #expect(device(state: .unavailable).listTier == 3)
    }

    @Test("The list orders in use, then free, then off, then disconnected, keeping the daemon's order inside")
    func orderingIsStable() {
        let off = device(id: "off", state: .stopped)
        let disconnected = device(id: "gone", state: .unavailable, physical: true, presence: .disconnected)
        let free = device(id: "free", state: .started, physical: true, presence: .connected)
        let other = device(id: "other", state: .started, physical: true, presence: .connected, holder: Self.holder)
        let on = device(id: "on", state: .started)
        let inUse = device(id: "use", state: .started, physical: true, presence: .connected, usage: usage(.inUse))
        let sorted = DeviceListOrdering.sorted([off, disconnected, free, other, on, inUse])
        #expect(sorted.map(\.id) == ["on", "use", "free", "other", "off", "gone"])
        #expect(DeviceListOrdering.signature(sorted) == ["on:0", "use:0", "free:1", "other:1", "off:2", "gone:3"])
    }

    @Test("Only a known, disconnected physical device Trail was not asked to use can be forgotten")
    func forgetting() {
        #expect(device(state: .unavailable, physical: true, presence: .disconnected).canForget)
        #expect(!device(state: .unavailable, physical: true, presence: .disconnected, known: false).canForget)
        #expect(!device(state: .started, physical: true, presence: .connected).canForget)
        #expect(!device(state: .stopped).canForget)
        // A reconnecting device is still asked for: forgetting it would drop the request.
        #expect(!device(state: .unavailable, physical: true, presence: .disconnected, usage: usage(.reconnecting, requested: true)).canForget)
    }

    @Test("Only this Trail's own use lights the artwork")
    func artwork() {
        #expect(device(state: .started).lightsArtwork)
        #expect(device(state: .started, physical: true, presence: .connected, usage: usage(.inUse)).lightsArtwork)
        #expect(!device(state: .started, physical: true, presence: .connected).lightsArtwork)
        #expect(!device(state: .started, physical: true, presence: .connected, holder: Self.holder).lightsArtwork)
        #expect(!device(state: .stopped).lightsArtwork)
        #expect(!device(state: .unavailable, physical: true, presence: .disconnected).lightsArtwork)
    }

    @Test("The usage drives the display state of a connected physical device")
    func usageDisplayState() {
        func state(_ usage: DesktopDeviceUsageState) -> DesktopDeviceDisplayState {
            device(state: .started, physical: true, presence: .connected, usage: self.usage(usage)).displayState
        }
        #expect(state(.free) == .connected)
        #expect(state(.opening) == .opening)
        #expect(state(.inUse) == .inUse)
        #expect(state(.reconnecting) == .reconnecting)
        #expect(state(.failed) == .failed)
        #expect(DesktopDeviceDisplayState.opening.isTransition)
        #expect(DesktopDeviceDisplayState.reconnecting.isTransition)
        #expect(!DesktopDeviceDisplayState.inUse.isTransition)
    }

    @Test("A physical device opens a session only while in use; usage nil reads as free")
    func sessionGate() {
        let free = device(state: .started, physical: true, presence: .connected)
        #expect(!free.allowsWorkspaceSession)
        #expect(free.canUse)
        #expect(!free.canStopUsing)
        let inUse = device(state: .started, physical: true, presence: .connected, usage: usage(.inUse))
        #expect(inUse.allowsWorkspaceSession)
        #expect(!inUse.canUse)
        #expect(inUse.canStopUsing)
        let failed = device(state: .started, physical: true, presence: .connected, usage: usage(.failed))
        #expect(!failed.allowsWorkspaceSession)
        #expect(failed.canUse)
        #expect(failed.canStopUsing)
        #expect(!device(state: .started, physical: true, presence: .connected, holder: Self.holder).canUse)
        #expect(!device(state: .unavailable, physical: true, presence: .disconnected).canUse)
        // A virtual device is powered, never used.
        #expect(device(state: .started).allowsWorkspaceSession)
        #expect(!device(state: .started).canUse)
        #expect(!device(state: .started).canStopUsing)
    }

    @Test("A CLI whose command ended (grace only) does not ask; a running one and an agent do")
    func confirmationRuleCLIActivity() {
        func device(_ client: DesktopDeviceUsageClient) -> DesktopDevice {
            let usage = DesktopDeviceUsage(state: .inUse, requested: true, activeOperations: 0, clients: [client])
            return self.device(state: .started, physical: true, presence: .connected, usage: usage)
        }
        #expect(!device(DesktopDeviceUsageClient(kind: .cli, instanceID: "x", active: false)).hasAgentOrCLIClient)
        #expect(device(DesktopDeviceUsageClient(kind: .cli, instanceID: "x", active: true)).hasAgentOrCLIClient)
        #expect(device(DesktopDeviceUsageClient(kind: .mcp, instanceID: "x", active: false)).hasAgentOrCLIClient)
    }

    @Test("A client kind this build does not know stays on the list as an external client")
    func unknownClientKindIsKept() {
        let wire = DeviceUsage(state: .inUse, requested: true, clients: [
            DeviceUsageClient(kind: "future-agent", instanceID: "x", active: true),
            DeviceUsageClient(kind: "future-agent", instanceID: "y", active: false),
        ])
        let mapped = DesktopDeviceUsage(wire)
        #expect(mapped.clients.map(\.kind) == [.other, .other])
        #expect(mapped.clients[0].interruptsWhenUseStops)
        #expect(!mapped.clients[1].interruptsWhenUseStops)
    }

    @Test("Stop Using confirms only when an agent or the CLI also uses the device")
    func confirmationRule() {
        let alone = DesktopDeviceUsage(state: .inUse, requested: true, activeOperations: 0, clients: [
            DesktopDeviceUsageClient(kind: .desktop, instanceID: "me"),
            DesktopDeviceUsageClient(kind: .desktop, instanceID: "other-window"),
        ])
        #expect(!device(state: .started, physical: true, presence: .connected, usage: alone).hasAgentOrCLIClient)
        for kind in [DesktopDeviceUsageClient.Kind.cli, .mcp] {
            let shared = DesktopDeviceUsage(state: .inUse, requested: true, activeOperations: 1, clients: [
                DesktopDeviceUsageClient(kind: .desktop, instanceID: "me"),
                DesktopDeviceUsageClient(kind: kind, instanceID: "x"),
            ])
            #expect(device(state: .started, physical: true, presence: .connected, usage: shared).hasAgentOrCLIClient)
        }
    }

    private func usage(_ state: DesktopDeviceUsageState, requested: Bool = true) -> DesktopDeviceUsage {
        DesktopDeviceUsage(state: state, requested: requested, activeOperations: 0)
    }

    private static let holder = TrailDeviceHolder(
        processID: 4123, dataHome: "/tmp/other", executable: nil, buildIdentity: nil, sinceMilliseconds: 0
    )

    @Test("The sidebar powers and deletes only virtual devices; delete is open while the device is on")
    func virtualDeviceMenuActions() {
        #expect(device(state: .stopped).canPowerOn)
        #expect(!device(state: .stopped).canPowerOff)
        #expect(device(state: .started).canPowerOff)
        #expect(!device(state: .started).canPowerOn)
        #expect(!device(state: .transitioning).canPowerOn)
        #expect(!device(state: .transitioning).canPowerOff)
        #expect(device(state: .stopped).canDelete)
        #expect(device(state: .started).canDelete)
        #expect(!device(state: .transitioning).canDelete)
        #expect(!device(state: .unavailable).canDelete)
        #expect(!device(state: .started, physical: true, presence: .connected).canDelete)
        #expect(!device(state: .started, physical: true, presence: .connected).canPowerOff)
    }

    @Test("The platform identifier is the device ID after its namespace, percent-decoded")
    func nativeIdentifier() {
        #expect(device(id: "ios-simulator:8F3A1B7E-52C4").nativeIdentifier == "8F3A1B7E-52C4")
        #expect(device(id: "android-emulator:Pixel%209%20Pro").nativeIdentifier == "Pixel 9 Pro")
        #expect(device(id: "android-device:ZY22").nativeIdentifier == "ZY22")
    }

    private func device(
        id: String = "device",
        platform: DesktopDevicePlatform = .iOS,
        name: String = "iPhone 17",
        runtime: String? = nil,
        state: DesktopDeviceState = .stopped,
        hardwareModel: String? = nil,
        physical: Bool = false,
        presence: DesktopDevicePresence? = nil,
        known: Bool = true,
        diagnosticCode: String? = nil,
        holder: TrailDeviceHolder? = nil,
        usage: DesktopDeviceUsage? = nil
    ) -> DesktopDevice {
        DesktopDevice(
            id: id,
            reference: "device",
            platform: platform,
            name: name,
            runtime: runtime,
            state: state,
            readiness: .notProbed,
            diagnosticCode: diagnosticCode,
            hardwareModel: hardwareModel,
            isPhysical: physical,
            presence: presence,
            isKnown: known,
            holder: holder,
            usage: usage
        )
    }
}
