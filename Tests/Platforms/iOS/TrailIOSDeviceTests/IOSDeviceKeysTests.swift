import Foundation
import Testing
@testable import TrailIOSDevice
import TrailRuntime

@Suite("IOSDeviceKeyMap")
struct IOSDeviceKeyMapTests {
    private typealias Stroke = IOSDeviceKeyMap.Stroke
    private static let shift = IOSDeviceKeyMap.leftShift
    private static let option = IOSDeviceKeyMap.leftOption

    @Test("One character", arguments: [
        (Character("a"), [Stroke(usage: 0x04)]),
        ("z", [Stroke(usage: 0x1D)]),
        ("A", [Stroke(modifiers: [shift], usage: 0x04)]),
        ("1", [Stroke(usage: 0x1E)]),
        ("0", [Stroke(usage: 0x27)]),
        ("@", [Stroke(modifiers: [shift], usage: 0x1F)]),
        (" ", [Stroke(usage: 0x2C)]),
        ("\n", [Stroke(usage: 0x28)]),
        ("\r\n", [Stroke(usage: 0x28)]), // one Character in Swift, one Return
        ("ç", [Stroke(modifiers: [option], usage: 0x06)]),
        ("Ç", [Stroke(modifiers: [option, shift], usage: 0x06)]),
        ("é", [Stroke(modifiers: [option], usage: 0x08), Stroke(usage: 0x08)]),
        ("Ã", [Stroke(modifiers: [option], usage: 0x11), Stroke(modifiers: [shift], usage: 0x04)]),
        ("ü", [Stroke(modifiers: [option], usage: 0x18), Stroke(usage: 0x18)]),
    ] as [(Character, [IOSDeviceKeyMap.Stroke])])
    func strokes(character: Character, expected: [IOSDeviceKeyMap.Stroke]) {
        #expect(IOSDeviceKeyMap.strokes(for: character) == expected)
    }

    @Test("Characters the U.S. layout cannot type", arguments: [Character("😀"), "ñ̃", "日", "ő"])
    func untypeable(character: Character) {
        #expect(IOSDeviceKeyMap.strokes(for: character) == nil)
    }

    @Test("Text stops at its first untypeable character")
    func textWithUntypeable() {
        #expect(IOSDeviceKeyMap.strokes(for: "ok😀") == .failure(.init(character: "😀")))
    }

    @Test("Empty text has no strokes")
    func emptyText() {
        #expect(IOSDeviceKeyMap.strokes(for: "") == .success([]))
    }

    @Test("Every named key has its own usage")
    func namedKeys() {
        #expect(InputKey.allCases.map(IOSDeviceKeyMap.usage(of:)) == [0x28, 0x2A, 0x2B, 0x29, 0x2C, 0x52, 0x51, 0x50, 0x4F])
    }

    @Test("A key with modifiers holds each left-hand modifier in stable order")
    func keyWithModifiers() {
        #expect(IOSDeviceKeyMap.stroke(for: .return, modifiers: []) == .init(usage: 0x28))
        #expect(
            IOSDeviceKeyMap.stroke(for: .return, modifiers: [.command, .shift])
                == .init(modifiers: [0xE1, 0xE3], usage: 0x28)
        )
        #expect(
            IOSDeviceKeyMap.stroke(for: .tab, modifiers: Set(InputKeyModifier.allCases))
                == .init(modifiers: [0xE1, 0xE0, 0xE2, 0xE3], usage: 0x2B)
        )
    }
}

@Suite("IOSDeviceButtonUsage")
struct IOSDeviceButtonUsageTests {
    @Test("Each Trail button's usage", arguments: [
        (HardwareButton.volumeUp, IOSDeviceButtonUsage(page: 0x0C, usage: 0xE9)),
        (.volumeDown, IOSDeviceButtonUsage(page: 0x0C, usage: 0xEA)),
        (.power, IOSDeviceButtonUsage(page: 0x0C, usage: 0x30)),
        (.action, IOSDeviceButtonUsage(page: 0x0B, usage: 0x2D)),
        (.cameraControl, nil),
    ] as [(HardwareButton, IOSDeviceButtonUsage?)])
    func usage(button: HardwareButton, expected: IOSDeviceButtonUsage?) {
        #expect(IOSDeviceButtonUsage(button) == expected)
    }
}

@Suite("IOSDeviceGenerationJSON.decodeOrientation")
struct IOSDeviceOrientationJSONTests {
    @Test("An answer with every field")
    func full() throws {
        let json = Data(#"{"ok":true,"orientation":"faceUp","nonFlatOrientation":"landscapeLeft","locked":true,"error":null}"#.utf8)
        #expect(try IOSDeviceGenerationJSON.decodeOrientation(json) == IOSDeviceOrientationState(
            orientation: .faceUp, nonFlatOrientation: .landscapeLeft, locked: true
        ))
    }

    @Test("An orientation the device names that Trail does not know is unknown, and stands for the non-flat one")
    func unknownName() throws {
        let json = Data(#"{"ok":true,"orientation":"sideways","error":null}"#.utf8)
        #expect(try IOSDeviceGenerationJSON.decodeOrientation(json) == IOSDeviceOrientationState(
            orientation: .unknown, nonFlatOrientation: .unknown, locked: false
        ))
    }

    @Test("A failure carries its kind")
    func failure() {
        let json = Data(#"{"ok":false,"error":{"kind":"timeout","message":"m"}}"#.utf8)
        #expect(throws: IOSDeviceInputFailure.timeout("m")) { try IOSDeviceGenerationJSON.decodeOrientation(json) }
    }

    @Test("A malformed answer")
    func malformed() {
        #expect(throws: IOSDeviceInputFailure.other("The orientation reply could not be read.")) {
            try IOSDeviceGenerationJSON.decodeOrientation(Data("nope".utf8))
        }
    }
}
