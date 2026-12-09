import Foundation
import TrailAPITypes

// MARK: - Screen reader
//
// The device's real screen reader on the channel: its state, the element under its
// cursor and what it says. Commands and the switch stay on their REST calls with the receipt.

public extension TrailObservationTopic where Value == TrailObservedReading<ScreenReaderStateResult> {
    /// On or off and which reader, as `screenReaderState` reads it. The daemon re-reads after every
    /// switch made through Trail (any client) and, on the iOS Simulator, when VoiceOver is switched
    /// in the device's own Settings; on the Android Emulator TalkBack switched outside Trail shows
    /// within about 2 s.
    static func screenReader(deviceID: String) -> Self {
        Self.reading(
            name: "screenReader",
            deviceID: deviceID,
            wire: Components.Schemas.ScreenReaderStateResponse.self
        ) { try OpenAPIWireClient.screenReaderStateResult($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<ScreenReaderReadResult> {
    /// The element under the reader's cursor, as `readScreenReader(.cursor)` reads it; unavailable
    /// while the reader is off. Re-read after every command or cursor move made through Trail and
    /// whenever the reader speaks (a touch moves the cursor without a command).
    static func screenReaderCursor(deviceID: String) -> Self {
        Self.reading(
            name: "screenReaderCursor",
            deviceID: deviceID,
            wire: Components.Schemas.ScreenReaderReadResponse.self
        ) { try OpenAPIWireClient.screenReaderReadResult($0, requested: .cursor) }
    }
}

public extension TrailObservationTopic where Value == ScreenReaderUtterance {
    /// Every phrase the reader says from the subscription on, one event each, in mark order. A
    /// command's receipt carries its phrases too and they also come here: keep the highest mark
    /// seen and skip what is at or below it.
    static func screenReaderSpeech(deviceID: String) -> Self {
        TrailObservationTopic(
            name: "screenReaderSpeech",
            deviceID: deviceID,
            wire: Components.Schemas.ScreenReaderUtterance.self
        ) { OpenAPIWireClient.utterance($0) }
    }
}
