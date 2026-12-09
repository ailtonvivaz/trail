import Foundation
import Testing
@testable import TrailIOSDevice
import TrailRuntime

@Suite("Generation replies of the Rust library (I1-c)")
struct IOSDeviceGenerationJSONTests {
    @Test("An opened generation decodes its transport, RSD port, services and lock state")
    func decodesOpen() throws {
        let json = #"{"ok":true,"info":{"transport":"network","rsdPort":58783,"services":["com.apple.mobile.notification_proxy.shim.remote"],"lock":"locked"},"error":null}"#
        let info = try IOSDeviceGenerationJSON.decodeOpen(Data(json.utf8))
        #expect(info.transport == .network)
        #expect(info.rsdPort == 58783)
        #expect(info.services == ["com.apple.mobile.notification_proxy.shim.remote"])
        #expect(info.lockState == .locked)
    }

    @Test("Failure kinds map to their cases; an unknown lock is nil")
    func decodesFailures() throws {
        let cases: [(String, IOSDeviceGenerationFailure)] = [
            ("untrusted", .untrusted("m")),
            ("locked", .locked("m")),
            ("not_found", .notFound("m")),
            ("unavailable", .unavailable("m")),
            ("weird", .other("m")),
        ]
        for (kind, expected) in cases {
            let json = #"{"ok":false,"info":null,"error":{"kind":"\#(kind)","message":"m"}}"#
            #expect(throws: expected) { try IOSDeviceGenerationJSON.decodeOpen(Data(json.utf8)) }
        }
        let unknown = #"{"ok":true,"info":{"transport":"usb","rsdPort":1,"services":[],"lock":"unknown"},"error":null}"#
        #expect(try IOSDeviceGenerationJSON.decodeOpen(Data(unknown.utf8)).lockState == nil)
        #expect(throws: IOSDeviceGenerationFailure.self) { try IOSDeviceGenerationJSON.decodeOpen(Data("{".utf8)) }
    }

    @Test("Ping replies, lock codes and event codes")
    func decodesPingAndCodes() throws {
        #expect(try IOSDeviceGenerationJSON.decodePing(Data(#"{"ok":true,"elapsedMs":3,"error":null}"#.utf8)) == 3)
        #expect(throws: IOSDeviceGenerationFailure.unavailable("gone")) {
            try IOSDeviceGenerationJSON.decodePing(
                Data(#"{"ok":false,"elapsedMs":null,"error":{"kind":"unavailable","message":"gone"}}"#.utf8)
            )
        }
        #expect(IOSDeviceGenerationJSON.lockState(code: 0) == nil)
        #expect(IOSDeviceGenerationJSON.lockState(code: 1) == .unlocked)
        #expect(IOSDeviceGenerationJSON.lockState(code: 2) == .locked)
        #expect(IOSDeviceGenerationJSON.event(code: 1, detail: nil) == .lockChanged)
        #expect(IOSDeviceGenerationJSON.event(code: 2, detail: nil) == .tunnelLost)
        #expect(IOSDeviceGenerationJSON.event(code: 3, detail: "lock read failed") == .issue("lock read failed"))
        #expect(IOSDeviceGenerationJSON.event(code: 9, detail: nil) == nil)
    }
}
