import Foundation
import Testing
import TrailRuntime
@testable import TrailTools

/// `/json/list` exactly as Metro (Expo SDK 57, RN 0.86) answered with the sample
/// app running on an iPhone 17 Pro simulator and an Android API 36 emulator at the same time.
private let liveTargets = #"""
[
  {"id":"4a9797838b2d9e73fe6b15653fe48006b0dea4e2-1","title":"com.trail.sample (iPhone 17 Pro (rn-devtools))",
   "description":"React Native Bridgeless [C++ connection]","appId":"com.trail.sample","type":"node",
   "devtoolsFrontendUrl":"/debugger-frontend/rn_fusebox.html?ws=%2Finspector%2Fdebug","deviceName":"iPhone 17 Pro (rn-devtools)",
   "reactNative":{"logicalDeviceId":"4a9797838b2d9e73fe6b15653fe48006b0dea4e2",
     "capabilities":{"nativePageReloads":true,"nativeSourceCodeFetching":false,"supportsMultipleDebuggers":true}},
   "webSocketDebuggerUrl":"ws://127.0.0.1:8081/inspector/debug?device=4a9797838b2d9e73fe6b15653fe48006b0dea4e2&page=1"},
  {"id":"cefbf297e8bdb9748913fe4009f25eb384652f1f-1","title":"com.trail.sample (Google sdk_gphone64_arm64)",
   "description":"React Native Bridgeless [C++ connection]","appId":"com.trail.sample","type":"node",
   "devtoolsFrontendUrl":"/debugger-frontend/rn_fusebox.html","deviceName":"sdk_gphone64_arm64 - 16 - API 36",
   "reactNative":{"logicalDeviceId":"cefbf297e8bdb9748913fe4009f25eb384652f1f",
     "capabilities":{"nativePageReloads":true,"nativeSourceCodeFetching":false,"supportsMultipleDebuggers":true}},
   "webSocketDebuggerUrl":"ws://127.0.0.1:8081/inspector/debug?device=cefbf297e8bdb9748913fe4009f25eb384652f1f&page=1"}
]
"""#

private func decodeLive() throws -> [MetroTarget] {
    try JSONDecoder().decode([MetroTarget].self, from: Data(liveTargets.utf8))
}

private func target(
    id: String, app: String = "com.trail.sample", deviceName: String, title: String? = nil,
    multiple: Bool = true
) -> MetroTarget {
    MetroTarget(
        id: id, title: title ?? "\(app) (\(deviceName))", description: "React Native Bridgeless [C++ connection]",
        appID: app, deviceName: deviceName, logicalDeviceID: String(id.split(separator: "-").first ?? ""),
        webSocketDebuggerURL: "ws://127.0.0.1:8081/inspector/debug?device=x&page=1",
        capabilities: ReactNativeTargetCapabilities(supportsMultipleDebuggers: multiple, nativePageReloads: true)
    )
}

@Suite("React Native target matching")
struct ReactNativeTargetMatcherTests {
    @Test("Decodes Metro's live list, capabilities and logical device id included")
    func decodesLiveList() throws {
        let targets = try decodeLive()
        #expect(targets.count == 2)
        #expect(targets[0].appID == "com.trail.sample")
        #expect(targets[0].logicalDeviceID == "4a9797838b2d9e73fe6b15653fe48006b0dea4e2")
        #expect(targets[0].capabilities.supportsMultipleDebuggers)
        #expect(targets[1].deviceName == "sdk_gphone64_arm64 - 16 - API 36")
    }

    @Test("One Metro, two devices: each device resolves its own target")
    func eachDeviceResolvesItsOwnTarget() throws {
        let targets = try decodeLive()
        let ios = ReactNativeTargetMatcher.match(
            targets, applicationID: "com.trail.sample",
            identity: .init(platform: .ios, name: "iPhone 17 Pro (rn-devtools)")
        )
        let android = ReactNativeTargetMatcher.match(
            targets, applicationID: "com.trail.sample",
            identity: .init(platform: .android, name: "sdk_gphone64_arm64")
        )
        #expect(ios == .matched(targets[0]))
        #expect(android == .matched(targets[1]))
    }

    @Test("Another app or another device is not found")
    func otherAppOrDeviceIsNotFound() throws {
        let targets = try decodeLive()
        #expect(ReactNativeTargetMatcher.match(
            targets, applicationID: "com.example.app",
            identity: .init(platform: .ios, name: "iPhone 17 Pro (rn-devtools)")
        ) == .notFound)
        #expect(ReactNativeTargetMatcher.match(
            targets, applicationID: "com.trail.sample",
            identity: .init(platform: .ios, name: "iPhone 18 Pro")
        ) == .notFound)
        // A model that is only a prefix of RN's token must not match.
        #expect(ReactNativeTargetMatcher.match(
            targets, applicationID: "com.trail.sample",
            identity: .init(platform: .android, name: "sdk_gphone64")
        ) == .notFound)
    }

    @Test("A physical Android model with spaces matches as whole words (moto g54)")
    func physicalModelWithSpaces() throws {
        // `/json/list` as Metro (Expo SDK 58, RN 0.88) answered for the moto g54 over `adb reverse`.
        let moto = target(
            id: "facbc6fb7bab11e8caa5dc70e60e0de02bdf0537-1", deviceName: "moto g54 5G - 15 - API 35",
            title: "com.trail.sample (motorola moto g54 5G)"
        )
        let targets = try decodeLive() + [moto]
        #expect(ReactNativeTargetMatcher.match(
            targets, applicationID: "com.trail.sample",
            identity: .init(platform: .android, name: "moto g54 5G")
        ) == .matched(moto))
        #expect(ReactNativeTargetMatcher.match(
            targets, applicationID: "com.trail.sample",
            identity: .init(platform: .android, name: "moto g5")
        ) == .notFound)
    }

    @Test("Two emulators of the same model are ambiguous, never guessed")
    func sameModelIsAmbiguous() {
        let first = target(id: "aaa-1", deviceName: "sdk_gphone64_arm64 - 16 - API 36")
        let second = target(id: "bbb-1", deviceName: "sdk_gphone64_arm64 - 16 - API 36")
        let match = ReactNativeTargetMatcher.match(
            [first, second], applicationID: "com.trail.sample",
            identity: .init(platform: .android, name: "sdk_gphone64_arm64")
        )
        #expect(match == .ambiguous([first, second]))
    }

    @Test("Several pages of one app instance resolve to the newest page")
    func newestPageWins() {
        let old = target(id: "aaa-1", deviceName: "iPhone 17 Pro")
        let new = target(id: "aaa-3", deviceName: "iPhone 17 Pro")
        #expect(ReactNativeTargetMatcher.match(
            [new, old], applicationID: "com.trail.sample", identity: .init(platform: .ios, name: "iPhone 17 Pro")
        ) == .matched(new))
    }
}

private struct FakeMetroHTTP: MetroHTTPFetching {
    var responses: [String: (String, Int)]
    var failure = false

    func get(_ url: URL) async throws -> (Data, Int) {
        if failure { throw URLError(.cannotConnectToHost) }
        guard let (body, code) = responses[url.path] else { return (Data(), 404) }
        return (Data(body.utf8), code)
    }
}

@Suite("Metro inspector client")
struct MetroInspectorClientTests {
    private let endpoint = MetroEndpoint(port: 8081)

    @Test("A running Metro lists its targets")
    func runningMetroListsTargets() async throws {
        let client = MetroInspectorClient(http: FakeMetroHTTP(responses: [
            "/status": ("packager-status:running", 200),
            "/json/list": (liveTargets, 200),
        ]))
        let targets = await client.targets(at: endpoint)
        #expect(targets?.count == 2)
    }

    @Test("Nothing listening, or something that is not Metro, is no Metro")
    func notMetroIsNil() async {
        #expect(await MetroInspectorClient(http: FakeMetroHTTP(responses: [:], failure: true)).targets(at: endpoint) == nil)
        #expect(await MetroInspectorClient(http: FakeMetroHTTP(responses: [
            "/status": ("<html>dev server</html>", 200),
        ])).targets(at: endpoint) == nil)
    }

    @Test("The origin sent is the endpoint's own base URL")
    func originIsBaseURL() {
        #expect(endpoint.origin == "http://127.0.0.1:8081")
        #expect(MetroEndpoint(host: "127.0.0.1", port: 19000).description == "127.0.0.1:19000")
    }
}

/// Answers by port: one Metro per port, each with its own targets.
private struct PortedMetroHTTP: MetroHTTPFetching {
    var listsByPort: [Int: String]

    func get(_ url: URL) async throws -> (Data, Int) {
        guard let port = url.port, let list = listsByPort[port] else { throw URLError(.cannotConnectToHost) }
        return url.path == "/status" ? (Data("packager-status:running".utf8), 200) : (Data(list.utf8), 200)
    }
}

@Suite("Metro on any host port")
struct HostMetroPortsTests {
    @Test("A listening socket of a process is read from libproc")
    func readsOwnListeningPort() throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(socket >= 0)
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(socket, 1) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        let port = Int(UInt16(bigEndian: address.sin_port))

        #expect(HostMetroPorts.listeningPorts(of: getpid()).contains(port))
        // Found by the process's own name too, as Metro is by `node`.
        var name = [CChar](repeating: 0, count: 64)
        proc_name(getpid(), &name, 64)
        #expect(HostMetroPorts.listeningPorts(processNames: [String(cString: name)]).contains(port))
    }

    @Test("Candidates start at Metro's default port")
    func defaultPortFirst() {
        #expect(HostMetroPorts.candidates().first == MetroEndpoint(port: 8081))
    }

    @Test("An app on a second Metro is found there, not reported missing on the first")
    func appOnSecondMetro() async throws {
        let other = #"[{"id":"a-1","title":"com.trail.sample (iPhone 17 Pro (rn-devtools))","description":"","appId":"com.trail.sample","deviceName":"iPhone 17 Pro (rn-devtools)","webSocketDebuggerUrl":"ws://127.0.0.1:8081/inspector/debug?device=a&page=1","reactNative":{"logicalDeviceId":"a","capabilities":{"nativePageReloads":true,"supportsMultipleDebuggers":true}}}]"#
        let exampleApp = #"[{"id":"b-1","title":"com.example.app.x27 (iPhone 17 Pro (rn-devtools))","description":"","appId":"com.example.app.x27","deviceName":"iPhone 17 Pro (rn-devtools)","webSocketDebuggerUrl":"ws://127.0.0.1:8082/inspector/debug?device=b&page=1","reactNative":{"logicalDeviceId":"b","capabilities":{"nativePageReloads":true,"supportsMultipleDebuggers":true}}}]"#
        let locator = ReactNativeInspectorLocator(client: MetroInspectorClient(http: PortedMetroHTTP(listsByPort: [
            8081: other, 8082: exampleApp,
        ])))

        let located = await locator.locate(
            applicationID: "com.example.app.x27",
            identity: .init(platform: .ios, name: "iPhone 17 Pro (rn-devtools)"),
            candidates: [MetroEndpoint(port: 8081), MetroEndpoint(port: 8082)]
        )

        #expect(located.status.state == .connected)
        #expect(located.status.metro == MetroEndpoint(port: 8082))
        #expect(located.target?.id == "b-1")
    }
}

/// A fake app side: a marker written through a target lands in the log of the device that runs it.
private actor FakeDevices: ReactNativeLogMarking {
    /// Target id → device that runs it.
    let runsOn: [String: String]
    private var logs: [String: AsyncThrowingStream<String, any Error>.Continuation] = [:]
    private(set) var written: [String] = []
    private(set) var opened = 0

    init(_ runsOn: [String: String]) { self.runsOn = runsOn }

    func openLog(device: String) -> ReactNativeDeviceLog {
        opened += 1
        let (stream, continuation) = AsyncThrowingStream<String, any Error>.makeStream()
        logs[device] = continuation
        return ReactNativeDeviceLog(messages: stream) { continuation.finish() }
    }

    nonisolated func writeMarker(_ marker: String, through target: MetroTarget, origin _: String) async -> Bool {
        guard target.capabilities.supportsMultipleDebuggers else { return false }
        await deliver(marker, through: target)
        return true
    }

    private func deliver(_ marker: String, through target: MetroTarget) {
        written.append(target.id)
        if let device = runsOn[target.id] { logs[device]?.yield("[javascript] \(marker)") }
    }
}

private func proof(_ devices: FakeDevices, device: String) throws -> ReactNativeOwnershipProof {
    let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: device)
    return ReactNativeOwnershipProof(deviceID: deviceID) { await devices.openLog(device: device) }
}

private func physicalIPhone() -> ReactNativeDeviceIdentity {
    ReactNativeDeviceIdentity(
        platform: .ios, name: "iPhone de Ada", alternativeNames: ["iPhone"], requiresOwnershipProof: true
    )
}

private func fastOwnership(_ devices: FakeDevices) -> ReactNativeTargetOwnership {
    ReactNativeTargetOwnership(
        marker: devices, deadline: .milliseconds(300), rewrites: [.milliseconds(50)], retryAfter: .seconds(30)
    )
}

private func list(_ targets: [MetroTarget]) -> String {
    let items = targets.map { target in
        #"{"id":"\#(target.id)","title":"\#(target.title)","description":"","appId":"\#(target.appID ?? "")","deviceName":"\#(target.deviceName ?? "")","webSocketDebuggerUrl":"ws://127.0.0.1:8081/inspector/debug?device=x&page=1","reactNative":{"logicalDeviceId":"\#(target.logicalDeviceID ?? "")","capabilities":{"nativePageReloads":true,"supportsMultipleDebuggers":\#(target.capabilities.supportsMultipleDebuggers)}}}"#
    }
    return "[" + items.joined(separator: ",") + "]"
}

@Suite("React Native on a physical iPhone")
struct ReactNativePhysicalIPhoneTests {
    @Test("The app's generic \"iPhone\" matches the physical iPhone, as Metro listed it live")
    func genericNameMatches() {
        let live = target(
            id: "e6eec2a1c0728aeed47ab6d7d1149deef2732167-1", deviceName: "iPhone", title: "com.trail.sample (iPhone)"
        )
        let simulator = target(id: "aaa-1", deviceName: "iPhone 17 Pro")
        #expect(ReactNativeTargetMatcher.match(
            [live, simulator], applicationID: "com.trail.sample", identity: physicalIPhone()
        ) == .matched(live))
        // The Simulator still finds only its own target.
        #expect(ReactNativeTargetMatcher.match(
            [live, simulator], applicationID: "com.trail.sample",
            identity: .init(platform: .ios, name: "iPhone 17 Pro")
        ) == .matched(simulator))
    }

    @Test("Other devices: a Simulator's name is excluded, a physical iPhone's generic name contested")
    func otherDevicesShapeTheIdentity() throws {
        let simulator = try DeviceDescriptor(
            deviceID: try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIM"), platform: .iOS,
            environment: .simulator, name: "iPhone", runtime: "iOS", observedState: .started,
            observedMonotonicNanoseconds: 1
        )
        let otherPhone = try DeviceDescriptor(
            deviceID: try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008130"), platform: .iOS,
            environment: .physical, name: "iPhone Teste", runtime: "iOS 27.3", hardwareModel: "iPhone16,1",
            observedState: .started,
            physicalConnection: PhysicalDeviceConnection(transports: [.usb], activeTransport: .usb, hardwareModel: "iPhone16,1"),
            observedMonotonicNanoseconds: 1
        )
        let identity = physicalIPhone().excluding(otherDevices: [simulator, otherPhone])
        #expect(identity.excludedNames == ["iPhone", "iPhone Teste"])
        #expect(identity.contestedNames == ["iPhone"])
        // The Simulator named "iPhone" keeps its target from the physical iPhone.
        let simulatorTarget = target(id: "aaa-1", deviceName: "iPhone")
        #expect(ReactNativeTargetMatcher.match(
            [simulatorTarget], applicationID: "com.trail.sample", identity: identity
        ) == .notFound)
    }

    @Test("A Simulator named \"iPhone\" does not claim a physical iPhone's target by name")
    func simulatorNamedLikeTheGenericNameIsContested() {
        let physicalTarget = target(id: "bbb-1", deviceName: "iPhone")
        let simulator = ReactNativeDeviceIdentity(platform: .ios, name: "iPhone", contestedNames: ["iPhone"])
        #expect(ReactNativeTargetMatcher.match(
            [physicalTarget], applicationID: "com.trail.sample", identity: simulator
        ) == .notFound)
    }

    @Test("The title still names the device when deviceName is something else")
    func titleFallback() {
        let simulatorTarget = target(id: "aaa-1", deviceName: "iPhone Simulator", title: "com.trail.sample (iPhone 17 Pro)")
        #expect(ReactNativeTargetMatcher.match(
            [simulatorTarget], applicationID: "com.trail.sample", identity: .init(platform: .ios, name: "iPhone 17 Pro")
        ) == .matched(simulatorTarget))
    }

    @Test("The generic name follows the hardware family")
    func appleGenericNames() {
        #expect(ReactNativeDeviceIdentity.appleGenericNames(hardwareModel: "iPhone18,1") == ["iPhone"])
        #expect(ReactNativeDeviceIdentity.appleGenericNames(hardwareModel: "iPad8,3") == ["iPad"])
        #expect(ReactNativeDeviceIdentity.appleGenericNames(hardwareModel: "iPod9,1") == ["iPod touch"])
        #expect(ReactNativeDeviceIdentity.appleGenericNames(hardwareModel: nil) == ["iPhone", "iPad"])
    }

    @Test("Two iPhones on one Metro: each picks the target whose marker reaches its own log")
    func logChallengePicksTheDevice() async throws {
        let mine = target(id: "aaa-1", deviceName: "iPhone")
        let other = target(id: "bbb-1", deviceName: "iPhone")
        let devices = FakeDevices(["aaa-1": "A", "bbb-1": "B"])
        let locator = ReactNativeInspectorLocator(
            client: MetroInspectorClient(http: PortedMetroHTTP(listsByPort: [8081: list([mine, other])])),
            ownership: fastOwnership(devices)
        )
        let onA = await locator.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(devices, device: "A")
        )
        #expect(onA.status.state == .connected)
        #expect(onA.target?.id == "aaa-1")
        let onB = await locator.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(devices, device: "B")
        )
        #expect(onB.target?.id == "bbb-1")

        // Proven once per app instance: the next look opens no log and writes nothing.
        let opened = await devices.opened
        let writes = await devices.written.count
        _ = await locator.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(devices, device: "A")
        )
        #expect(await devices.opened == opened)
        #expect(await devices.written.count == writes)
    }

    @Test("The only \"iPhone\" target runs on the other iPhone: unproven until that iPhone proves it")
    func singleGenericTargetOfAnotherIPhone() async throws {
        let others = target(id: "bbb-1", deviceName: "iPhone")
        let devices = FakeDevices(["bbb-1": "B"])
        let locator = ReactNativeInspectorLocator(
            client: MetroInspectorClient(http: PortedMetroHTTP(listsByPort: [8081: list([others])])),
            ownership: fastOwnership(devices)
        )
        // A marker that never reached A's log proves nothing (A's log may not be flowing yet).
        let located = await locator.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(devices, device: "A")
        )
        #expect(located.status.state == .ambiguousTarget)
        #expect(located.target == nil)
        // Not challenged again for a while: a status poll does not write every beat.
        let writes = await devices.written.count
        _ = await locator.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(devices, device: "A")
        )
        #expect(await devices.written.count == writes)

        // Once B proves it, A knows the target is not its own.
        #expect(await locator.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(devices, device: "B")
        ).target?.id == "bbb-1")
        #expect(await locator.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(devices, device: "A")
        ).status.state == .targetNotFound)
    }

    @Test("A target that allows one debugger, or no proof at all, stays ambiguous; Trail never guesses")
    func unprovenStaysAmbiguous() async throws {
        let exclusive = target(id: "aaa-1", deviceName: "iPhone", multiple: false)
        let devices = FakeDevices(["aaa-1": "A"])
        let locator = ReactNativeInspectorLocator(
            client: MetroInspectorClient(http: PortedMetroHTTP(listsByPort: [8081: list([exclusive])])),
            ownership: fastOwnership(devices)
        )
        #expect(await locator.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(devices, device: "A")
        ).status.state == .ambiguousTarget)
        // Asking would take the app from React Native DevTools.
        #expect(await devices.written.isEmpty)

        let open = target(id: "bbb-1", deviceName: "iPhone")
        let withoutProof = ReactNativeInspectorLocator(
            client: MetroInspectorClient(http: PortedMetroHTTP(listsByPort: [8081: list([open])])),
            ownership: fastOwnership(devices)
        )
        #expect(await withoutProof.locate(
            applicationID: "com.trail.sample", identity: physicalIPhone(), candidates: [MetroEndpoint(port: 8081)]
        ).status.state == .ambiguousTarget)
    }

    @Test("The only physical iPhone takes a lone target that cannot be challenged; one that can must prove itself")
    func lonePhysicalDevice() async throws {
        let exclusive = target(id: "aaa-1", deviceName: "iPhone", multiple: false)
        let devices = FakeDevices([:])
        let locator = ReactNativeInspectorLocator(
            client: MetroInspectorClient(http: PortedMetroHTTP(listsByPort: [8081: list([exclusive])])),
            ownership: fastOwnership(devices)
        )
        let alone = ReactNativeDeviceIdentity(
            platform: .ios, name: "iPhone de Ada", alternativeNames: ["iPhone"],
            requiresOwnershipProof: true, hasPhysicalPeers: false
        )
        let located = await locator.locate(
            applicationID: "com.trail.sample", identity: alone, candidates: [MetroEndpoint(port: 8081)]
        )
        #expect(located.target?.id == "aaa-1")
        #expect(await devices.written.isEmpty)

        // A target that can prove itself still must: another phone Trail does not know may run it.
        let strangers = FakeDevices(["bbb-1": "Z"])
        let open = ReactNativeInspectorLocator(
            client: MetroInspectorClient(http: PortedMetroHTTP(listsByPort: [8081: list([target(id: "bbb-1", deviceName: "iPhone")])])),
            ownership: fastOwnership(strangers)
        )
        #expect(await open.locate(
            applicationID: "com.trail.sample", identity: alone, candidates: [MetroEndpoint(port: 8081)],
            proof: try proof(strangers, device: "A")
        ).status.state == .ambiguousTarget)
    }

    @Test("A proof without a logical device id is not remembered: a page id may name another device later")
    func pageIDProofIsNotCached() async throws {
        let bare = MetroTarget(
            id: "0-1", title: "com.trail.sample (iPhone)", description: "", appID: "com.trail.sample",
            deviceName: "iPhone", logicalDeviceID: nil, webSocketDebuggerURL: "ws://127.0.0.1:8081/x",
            capabilities: .init(supportsMultipleDebuggers: true, nativePageReloads: true)
        )
        let devices = FakeDevices(["0-1": "A"])
        let ownership = fastOwnership(devices)
        let proofA = try proof(devices, device: "A")
        #expect(await ownership.owner(among: [bare], proof: proofA, origin: "http://127.0.0.1:8081") == .owned(bare))
        let opened = await devices.opened
        #expect(await ownership.owner(among: [bare], proof: proofA, origin: "http://127.0.0.1:8081") == .owned(bare))
        #expect(await devices.opened == opened + 1)
    }

    @Test("Only Trail's exact marker line is recognised, to leave it out of the logs Trail shows")
    func markerRecognised() {
        let marker = ReactNativeOwnershipMarker.make()
        #expect(ReactNativeOwnershipMarker.isMarker(marker))
        #expect(ReactNativeOwnershipMarker.isMarker(" trail-probe-b5382d267624a0d6\n"))
        #expect(!ReactNativeOwnershipMarker.isMarker("trail-probe-b5382d26"))
        #expect(!ReactNativeOwnershipMarker.isMarker("user said trail-probe-b5382d267624a0d6"))
        #expect(!ReactNativeOwnershipMarker.isMarker("trail-probe-zzzzzzzzzzzzzzzz"))
    }

    @Test("The marker goes through React Native's logging hook, never the JavaScript console")
    func markerExpression() {
        let expression = CDPReactNativeLogMarker.expression(marker: "trail-probe-0a1b")
        #expect(expression.contains("nativeLoggingHook"))
        #expect(expression.contains("\"trail-probe-0a1b\""))
        #expect(!expression.contains("console"))
    }
}
