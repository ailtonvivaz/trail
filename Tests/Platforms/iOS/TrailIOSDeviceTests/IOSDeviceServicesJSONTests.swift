import Foundation
import Testing
@testable import TrailIOSDevice

@Suite("Device tool replies of the Rust library (TF-1)")
struct IOSDeviceServicesJSONTests {
    private func data(_ json: String) -> Data { Data(json.utf8) }

    @Test("The app list decodes every flag and nullable version")
    func decodesApps() throws {
        let json = #"""
        {"apps":[{"bundleIdentifier":"com.example.app","name":"Example","path":"/private/var/containers/Bundle/Application/X/Example.app","version":"1.2","bundleVersion":null,"isRemovable":true,"isFirstParty":false,"isDeveloperApp":true,"isInternal":false,"isHidden":false,"isAppClip":false}],"ok":true,"error":null}
        """#
        let apps = try IOSDeviceServicesJSON.decodeApps(data(json))
        #expect(apps.count == 1)
        #expect(apps[0].bundleIdentifier == "com.example.app")
        #expect(apps[0].version == "1.2")
        #expect(apps[0].bundleVersion == nil)
        #expect(apps[0].isDeveloperApp)
        #expect(!apps[0].isHidden)
    }

    @Test("Launch, processes and signal replies decode their results")
    func decodesLaunchProcessesSignal() throws {
        let launch = #"{"ok":true,"error":null,"launch":{"pid":812,"processIdentifierVersion":3,"executable":"Example"}}"#
        #expect(try IOSDeviceServicesJSON.decodeLaunch(data(launch)) == IOSDeviceLaunchedProcess(
            pid: 812, processIdentifierVersion: 3, executable: "Example"
        ))
        let processes = #"{"ok":true,"error":null,"processes":[{"pid":1,"executable":"file:///sbin/launchd"},{"pid":2,"executable":null}]}"#
        #expect(try IOSDeviceServicesJSON.decodeProcesses(data(processes)) == [
            IOSDeviceProcess(pid: 1, executable: "file:///sbin/launchd"),
            IOSDeviceProcess(pid: 2, executable: nil),
        ])
        let signal = #"{"ok":true,"error":null,"signal":{"pid":812,"signal":15}}"#
        #expect(try IOSDeviceServicesJSON.decodeSignal(data(signal)) == IOSDeviceSignalDelivery(pid: 812, signal: 15))
    }

    @Test("A termination event decodes the recorded status and tolerates missing fields")
    func decodesTermination() throws {
        let killed = #"{"pid":812,"terminatingSignal":9,"wasCoreDumpCreated":false,"exitCode":null}"#
        #expect(try IOSDeviceServicesJSON.decodeTermination(data(killed)) == IOSDeviceProcessTermination(
            pid: 812, terminatingSignal: 9, wasCoreDumpCreated: false, exitCode: nil
        ))
        let bare = #"{"pid":7}"#
        #expect(try IOSDeviceServicesJSON.decodeTermination(data(bare)) == IOSDeviceProcessTermination(pid: 7))
        #expect(throws: IOSDeviceServiceFailure.self) { try IOSDeviceServicesJSON.decodeTermination(data("[]")) }
    }

    @Test("A notification event decodes its name")
    func decodesNotification() throws {
        let json = #"{"name":"com.apple.mobile.application_installed"}"#
        #expect(try IOSDeviceServicesJSON.decodeNotification(data(json))
            == IOSDeviceNotification(name: "com.apple.mobile.application_installed"))
    }

    @Test("The icon needs its PNG beside the metadata")
    func decodesIcon() throws {
        let json = #"{"ok":true,"error":null,"icon":{"pixelWidth":60.0,"pixelHeight":60.0,"isPlaceholder":false}}"#
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let icon = try IOSDeviceServicesJSON.decodeIcon(data(json), png: png)
        #expect(icon == IOSDeviceAppIcon(png: png, pixelWidth: 60, pixelHeight: 60, isPlaceholder: false))
        #expect(throws: IOSDeviceServiceFailure.other("The icon reply carried no image.")) {
            try IOSDeviceServicesJSON.decodeIcon(data(json), png: nil)
        }
    }

    @Test("File listings, pulls and acknowledgements decode")
    func decodesFiles() throws {
        #expect(try IOSDeviceServicesJSON.decodeEntries(data(#"{"ok":true,"error":null,"entries":["a.ips","b.ips"]}"#)) == ["a.ips", "b.ips"])
        #expect(try IOSDeviceServicesJSON.decodePulled(data(#"{"ok":true,"error":null,"pulled":{"bytes":2048}}"#)) == 2048)
        try IOSDeviceServicesJSON.decodeAck(data(#"{"ok":true,"error":null}"#))
    }

    @Test("Failure kinds map to their cases; an unreadable body is other")
    func decodesFailures() throws {
        let cases: [(String, IOSDeviceServiceFailure)] = [
            ("unavailable", .unavailable("m")),
            ("refused", .refused("m")),
            ("timeout", .timeout("m")),
            ("backoff", .backingOff("m")),
            ("unsupported", .unsupported("m")),
            ("rejected", .rejected("m")),
            ("weird", .other("m")),
        ]
        for (kind, expected) in cases {
            let json = #"{"ok":false,"error":{"kind":"\#(kind)","message":"m"}}"#
            #expect(throws: expected) { try IOSDeviceServicesJSON.decodeAck(data(json)) }
            #expect(throws: expected) { try IOSDeviceServicesJSON.decodeApps(data(json)) }
        }
        #expect(throws: IOSDeviceServiceFailure.self) { try IOSDeviceServicesJSON.decodeApps(data("{")) }
        // ok without the operation's field is unreadable, not an empty result.
        #expect(throws: IOSDeviceServiceFailure.self) { try IOSDeviceServicesJSON.decodeApps(data(#"{"ok":true,"error":null}"#)) }
    }

    @Test("The tunnel proof: lost beats the kind, alive and absent keep it")
    func decodesTunnelProof() throws {
        let cases: [(String, String?, IOSDeviceServiceFailure)] = [
            ("timeout", "alive", .timeout("m")),
            ("unavailable", "alive", .unavailable("m")),
            ("timeout", "lost", .tunnelLost("m")),
            ("unavailable", "lost", .tunnelLost("m")),
            ("timeout", nil, .timeout("m")),
            ("timeout", "unknown-text", .timeout("m")),
        ]
        for (kind, tunnel, expected) in cases {
            let field = tunnel.map { #","tunnel":"\#($0)""# } ?? ""
            let json = #"{"ok":false,"error":{"kind":"\#(kind)","message":"m"\#(field)}}"#
            #expect(throws: expected) { try IOSDeviceServicesJSON.decodeAck(data(json)) }
            #expect(throws: expected) { try IOSDeviceServicesJSON.decodeApps(data(json)) }
        }
    }

    @Test("A channel that ends with the tunnel lost carries .tunnelLost")
    func decodesChannelEndWithTunnelLost() throws {
        let ended = try #require(IOSDeviceServicesJSON.decodeChannelEvent(
            data(#"{"kind":"ended","error":{"kind":"unavailable","message":"m","tunnel":"lost"}}"#)
        ))
        #expect(ended == .ended(.tunnelLost("m")))
    }

    @Test("Channel events: elements keep their JSON, the end carries its failure, unknown kinds are nil")
    func decodesChannelEvents() throws {
        let element = try #require(IOSDeviceServicesJSON.decodeChannelEvent(
            data(#"{"kind":"element","value":{"pid":812,"reason":"exit"}}"#)
        ))
        guard case let .element(value) = element else {
            Issue.record("expected an element")
            return
        }
        let object = try #require(try JSONSerialization.jsonObject(with: value) as? [String: Any])
        #expect(object["pid"] as? Int == 812)
        #expect(object["reason"] as? String == "exit")

        #expect(IOSDeviceServicesJSON.decodeChannelEvent(data(#"{"kind":"ended","error":null}"#)) == .ended(nil))
        #expect(IOSDeviceServicesJSON.decodeChannelEvent(
            data(#"{"kind":"ended","error":{"kind":"unavailable","message":"link cut"}}"#)
        ) == .ended(.unavailable("link cut")))
        #expect(IOSDeviceServicesJSON.decodeChannelEvent(data(#"{"kind":"mystery"}"#)) == nil)
        #expect(IOSDeviceServicesJSON.decodeChannelEvent(data("nope")) == nil)
    }

    @Test("A file domain names itself for the library and carries its identifier")
    func fileDomains() {
        #expect(IOSDeviceFileDomain.appDataContainer(bundleIdentifier: "com.example.app").wireName == "appDataContainer")
        #expect(IOSDeviceFileDomain.appDataContainer(bundleIdentifier: "com.example.app").identifier == "com.example.app")
        #expect(IOSDeviceFileDomain.appGroupDataContainer(groupIdentifier: "group.x").wireName == "appGroupDataContainer")
        #expect(IOSDeviceFileDomain.temporary.identifier.isEmpty)
        #expect(IOSDeviceFileDomain.systemCrashLogs.wireName == "systemCrashLogs")
        #expect(IOSDeviceSignal.terminate.rawValue == 15)
        #expect(IOSDeviceSignal.kill.rawValue == 9)
    }
}
