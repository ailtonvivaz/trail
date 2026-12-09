import Foundation
import Testing
@testable import TrailIOSDevice

@Suite("Media replies and stream events of the Rust library (I1-d)")
struct IOSDeviceMediaJSONTests {
    @Test("A status decodes its streams, lowercases their client session and tolerates nulls")
    func decodesStatus() throws {
        let json = #"""
        {"ok":true,"status":{"running":true,"listed":true,"streams":[
          {"clientSessionId":"F608FEA1-4AD9-4B5E-BE7B-DE38A2FBB0DF","remoteSsrc":2292078377,"payloadType":100},
          {"clientSessionId":null,"remoteSsrc":null,"payloadType":null}]},"error":null}
        """#
        let status = try IOSDeviceGenerationJSON.decodeMediaStatus(Data(json.utf8))
        #expect(status.running)
        #expect(status.listed)
        #expect(status.streams.count == 2)
        #expect(status.streams[0].clientSessionID == "f608fea1-4ad9-4b5e-be7b-de38a2fbb0df")
        #expect(status.streams[0].remoteSSRC == 2_292_078_377)
        #expect(status.streams[0].payloadType == 100)
        #expect(status.streams[1].clientSessionID == nil)
    }

    @Test("An answer of a shape not seen decodes as not listed")
    func decodesUnlistedStatus() throws {
        let json = #"{"ok":true,"status":{"running":true,"listed":false,"streams":[]},"error":null}"#
        let status = try IOSDeviceGenerationJSON.decodeMediaStatus(Data(json.utf8))
        #expect(status.running && !status.listed && status.streams.isEmpty)
    }

    @Test("Media failure kinds map to their cases")
    func decodesFailures() {
        let cases: [(String, IOSDeviceMediaFailure)] = [
            ("unavailable", .unavailable("m")),
            ("refused", .refused("m")),
            ("kept", .kept("m")),
            ("timeout", .timeout("m")),
            ("weird", .other("m")),
        ]
        for (kind, expected) in cases {
            let status = #"{"ok":false,"status":null,"error":{"kind":"\#(kind)","message":"m"}}"#
            #expect(throws: expected) { try IOSDeviceGenerationJSON.decodeMediaStatus(Data(status.utf8)) }
            let open = #"{"ok":false,"info":null,"error":{"kind":"\#(kind)","message":"m"}}"#
            #expect(throws: expected) { try IOSDeviceGenerationJSON.decodeStreamOpen(Data(open.utf8)) }
            let ack = #"{"ok":false,"error":{"kind":"\#(kind)","message":"m"}}"#
            #expect(throws: expected) { try IOSDeviceGenerationJSON.decodeMediaAck(Data(ack.utf8)) }
        }
        let lost = #"{"ok":false,"status":null,"error":{"kind":"unavailable","message":"m","tunnel":"lost"}}"#
        #expect(throws: IOSDeviceMediaFailure.tunnelLost("m")) {
            try IOSDeviceGenerationJSON.decodeMediaStatus(Data(lost.utf8))
        }
        #expect(throws: IOSDeviceMediaFailure.self) { try IOSDeviceGenerationJSON.decodeMediaStatus(Data("{".utf8)) }
    }

    @Test("A stream open and a confirmed stop decode")
    func decodesOpenAndAck() throws {
        let open = #"{"ok":true,"info":{"payloadType":100,"ssrc":7,"remoteSsrc":9},"error":null}"#
        let info = try IOSDeviceGenerationJSON.decodeStreamOpen(Data(open.utf8))
        #expect(info == IOSDeviceStreamInfo(payloadType: 100, ssrc: 7, remoteSSRC: 9))
        let bare = #"{"ok":true,"info":{"payloadType":null,"ssrc":null,"remoteSsrc":null},"error":null}"#
        #expect(try IOSDeviceGenerationJSON.decodeStreamOpen(Data(bare.utf8)).ssrc == nil)
        try IOSDeviceGenerationJSON.decodeMediaAck(Data(#"{"ok":true,"error":null}"#.utf8))
    }

    @Test("Stream callbacks become events; parameter sets are split by their length prefixes")
    func decodesStreamEvents() throws {
        let packed = Data([0, 0, 0, 2, 0x40, 1, 0, 0, 0, 3, 0x42, 1, 2, 0, 0, 0, 1, 0x44])
        #expect(
            IOSDeviceGenerationJSON.streamEvent(kind: 1, data: packed, flags: 1206, timestamp: 2622)
                == .parameterSets(
                    vps: Data([0x40, 1]),
                    sps: Data([0x42, 1, 2]),
                    pps: Data([0x44]),
                    visiblePixels: IOSDevicePixelSize(width: 1206, height: 2622)
                )
        )
        #expect(
            IOSDeviceGenerationJSON.streamEvent(kind: 1, data: packed, flags: 0, timestamp: 0)
                == .parameterSets(vps: Data([0x40, 1]), sps: Data([0x42, 1, 2]), pps: Data([0x44]), visiblePixels: nil)
        )
        let unit = Data([0, 0, 0, 1, 9])
        #expect(IOSDeviceGenerationJSON.streamEvent(kind: 2, data: unit, flags: 1, timestamp: 90000)
            == .accessUnit(unit, isSync: true, rtpTimestamp: 90000))
        #expect(IOSDeviceGenerationJSON.streamEvent(kind: 2, data: unit, flags: 0, timestamp: 1)
            == .accessUnit(unit, isSync: false, rtpTimestamp: 1))
        #expect(IOSDeviceGenerationJSON.streamEvent(kind: 3, data: Data("quiet".utf8), flags: 0, timestamp: 0) == .stalled("quiet"))
        #expect(IOSDeviceGenerationJSON.streamEvent(kind: 4, data: Data("gone".utf8), flags: 0, timestamp: 0) == .ended("gone"))
        #expect(IOSDeviceGenerationJSON.streamEvent(kind: 5, data: Data("pli".utf8), flags: 0, timestamp: 0) == .issue("pli"))
        #expect(IOSDeviceGenerationJSON.streamEvent(kind: 9, data: Data(), flags: 0, timestamp: 0) == nil)
    }

    @Test("Malformed parameter sets are refused, not guessed")
    func refusesMalformedParameterSets() {
        // Two sets, a truncated one, a zero length, trailing bytes.
        #expect(IOSDeviceGenerationJSON.parameterSets(in: Data([0, 0, 0, 1, 1, 0, 0, 0, 1, 2])) == nil)
        #expect(IOSDeviceGenerationJSON.parameterSets(in: Data([0, 0, 0, 5, 1])) == nil)
        #expect(IOSDeviceGenerationJSON.parameterSets(in: Data([0, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 0, 1, 3])) == nil)
        #expect(IOSDeviceGenerationJSON.parameterSets(in: Data([0, 0, 0, 1, 1, 0, 0, 0, 1, 2, 0, 0, 0, 1, 3, 9])) == nil)
        #expect(IOSDeviceGenerationJSON.streamEvent(kind: 1, data: Data([1]), flags: 0, timestamp: 0) == nil)
    }
}
