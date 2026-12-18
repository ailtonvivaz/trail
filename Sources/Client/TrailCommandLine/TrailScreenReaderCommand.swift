import ArgumentParser
import Foundation
import TrailClient

/// `trail screen-reader`: the device's real reader (VoiceOver, TalkBack), the same operations as
/// the MCP tool `get_screen_reader`/`set_screen_reader`.
struct TrailCommandScreenReaderEnvironment: Sendable {
    let state: @Sendable (String, Bool?) async throws -> ScreenReaderStateResult
    let command: @Sendable (String, ScreenReaderCommand) async throws -> ScreenReaderCommandResult
    let move: @Sendable (String, ScreenReaderCursorTarget) async throws -> ScreenReaderCommandResult
    let read: @Sendable (String, ScreenReaderReadKind, UInt64?) async throws -> ScreenReaderReadResult
    let setSpeechRate: @Sendable (String, Double) async throws -> ScreenReaderStateResult
    let setCaptionPanel: @Sendable (String, Bool) async throws -> ScreenReaderStateResult

    init(
        state: @escaping @Sendable (String, Bool?) async throws -> ScreenReaderStateResult,
        command: @escaping @Sendable (String, ScreenReaderCommand) async throws -> ScreenReaderCommandResult,
        move: @escaping @Sendable (String, ScreenReaderCursorTarget) async throws -> ScreenReaderCommandResult,
        read: @escaping @Sendable (String, ScreenReaderReadKind, UInt64?) async throws -> ScreenReaderReadResult,
        setSpeechRate: @escaping @Sendable (String, Double) async throws -> ScreenReaderStateResult = { _, _ in
            try refuse()
        },
        setCaptionPanel: @escaping @Sendable (String, Bool) async throws -> ScreenReaderStateResult = { _, _ in
            try refuse()
        }
    ) {
        self.state = state
        self.command = command
        self.move = move
        self.read = read
        self.setSpeechRate = setSpeechRate
        self.setCaptionPanel = setCaptionPanel
    }

    static let unavailable = Self(
        state: { _, _ in try refuse() },
        command: { _, _ in try refuse() },
        move: { _, _ in try refuse() },
        read: { _, _, _ in try refuse() }
    )

    static func live(client: TrailClient) -> Self {
        Self(
            state: { try await client.screenReaderState(deviceID: $0, enabled: $1) },
            command: { try await client.performScreenReaderCommand(deviceID: $0, command: $1) },
            move: { try await client.moveScreenReaderCursor(deviceID: $0, to: $1) },
            read: { try await client.readScreenReader(deviceID: $0, $1, since: $2) },
            setSpeechRate: { try await client.setScreenReaderSpeechRate(deviceID: $0, value: $1) },
            setCaptionPanel: { try await client.setScreenReaderCaptionPanel(deviceID: $0, shown: $1) }
        )
    }

    static func refuse<Result>() throws -> Result {
        throw TrailClientError(code: .capabilityUnavailable, message: "The screen reader is unavailable.")
    }
}

struct ScreenReaderCommandGroup: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "screen-reader",
        abstract: "Drive the device's screen reader (VoiceOver, TalkBack) and read its cursor and speech.",
        discussion: "Commands: next, previous, first, last, activate, longPress, rotorNext, rotorPrevious, "
            + "rotorDown, rotorUp, scrollUp, scrollDown, scrollLeft, scrollRight, escape, magicTap. "
            + "Trail never turns the reader on or off by itself; what it changed is restored on `off`.",
        subcommands: [Status.self, On.self, Off.self, Rate.self, CaptionPanel.self, Do.self, Move.self, Read.self]
    )

    struct Common: ParsableArguments {
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "status", abstract: "Is the reader on, and which.")
        @OptionGroup var common: Common
        mutating func run() async throws { try await runState(common, enabled: nil, command: "screen-reader.status") }
    }

    struct On: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "on", abstract: "Turn the reader on.")
        @OptionGroup var common: Common
        @OptionGroup var confirmation: TrailConfirmationOptions
        mutating func run() async throws {
            try await runState(common, enabled: true, command: "screen-reader.on", confirm: confirmation.confirm)
        }
    }

    struct Off: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "off",
            abstract: "Turn the reader off and restore what Trail changed."
        )
        @OptionGroup var common: Common
        @OptionGroup var confirmation: TrailConfirmationOptions
        mutating func run() async throws {
            try await runState(common, enabled: false, command: "screen-reader.off", confirm: confirmation.confirm)
        }
    }

    struct CaptionPanel: AsyncParsableCommand {
        enum Choice: String, ExpressibleByArgument, CaseIterable {
            case on, off
        }

        static let configuration = CommandConfiguration(
            commandName: "caption-panel",
            abstract: "Read whether the reader shows what it says on the screen, or show or hide its caption panel.",
            discussion: "The reader's own caption panel is a strip at the bottom of the screen with what it says "
                + "(VoiceOver on the iOS Simulator). It shows in screenshots and videos. It is the person's "
                + "preference: Trail never restores it when the reader goes off."
        )
        @Argument(help: "on shows the panel, off hides it. Omit to read it.") var choice: Choice?
        @OptionGroup var common: Common

        mutating func run() async throws {
            let common = common
            let choice = choice
            try await runCommand(command: "screen-reader.caption-panel", json: common.json) { environment, output in
                let selected = try await selectDevice(explicitDeviceID: common.device, environment: environment, output: output)
                let result = if let choice {
                    try await environment.screenReader.setCaptionPanel(selected.deviceID, choice == .on)
                } else {
                    try await environment.screenReader.state(selected.deviceID, nil)
                }
                guard let panel = result.captionPanel else {
                    throw TrailClientError(
                        code: .capabilityUnavailable,
                        message: "This device's screen reader has no caption panel Trail can show or hide.",
                        details: [.init(key: "reader", value: result.state.reader.rawValue)]
                    )
                }
                try output.success(
                    command: "screen-reader.caption-panel",
                    payload: result,
                    json: common.json,
                    human: "\(result.state.displayName) caption panel \(panel ? "on" : "off")"
                )
            }
        }
    }

    struct Rate: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "rate",
            abstract: "Read the reader's speech rate, or set it with a value.",
            discussion: "The value is in the reader's own scale: VoiceOver in percent of its slider "
                + "(0-100, 50 is the default and 100 the fastest), TalkBack as a multiple of the normal "
                + "rate (1 is normal). `trail screen-reader rate` prints the scale and range the device offers. "
                + "It is the person's preference: Trail never restores it when the reader goes off."
        )
        @Argument(help: "The new rate in the reader's scale (\"60\", \"60%\", \"1.5\", \"1.5x\"). Omit to read it.")
        var value: String?
        @OptionGroup var common: Common

        mutating func run() async throws {
            let common = common
            let requested = try value.map(parseSpeechRate)
            try await runCommand(command: "screen-reader.rate", json: common.json) { environment, output in
                let selected = try await selectDevice(explicitDeviceID: common.device, environment: environment, output: output)
                if let scale = requested?.scale {
                    // A suffix names a scale: refuse it when the reader keeps the other one.
                    let current = try await environment.screenReader.state(selected.deviceID, nil)
                    if let rate = current.speechRate, rate.scale != scale {
                        throw TrailClientError(
                            code: .invalidArgument,
                            message: "\(current.state.displayName) keeps its speech rate as a \(rate.scale.rawValue), "
                                + "not a \(scale.rawValue). Example: \(rate.with(rate.defaultValue).summary).",
                            details: [.init(key: "field", value: "speechRate")]
                        )
                    }
                }
                let result = if let requested {
                    try await environment.screenReader.setSpeechRate(selected.deviceID, requested.value)
                } else {
                    try await environment.screenReader.state(selected.deviceID, nil)
                }
                guard let rate = result.speechRate else {
                    throw TrailClientError(
                        code: .capabilityUnavailable,
                        message: "This device cannot read or set the screen reader's speech rate.",
                        details: [.init(key: "reader", value: result.state.reader.rawValue)]
                    )
                }
                try output.success(
                    command: "screen-reader.rate",
                    payload: result,
                    json: common.json,
                    human: screenReaderSpeechRateDescription(rate, state: result.state)
                )
            }
        }
    }

    struct Do: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "do",
            abstract: "Run one command of the reader's family (next, previous, activate, rotorNext, scrollDown…)."
        )
        @Argument(help: "The command.") var name: String
        @OptionGroup var common: Common

        mutating func run() async throws {
            let common = common
            guard let command = ScreenReaderCommand(rawValue: name) else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Unknown screen reader command '\(name)'. Use one of: "
                        + ScreenReaderCommand.allCases.map(\.rawValue).joined(separator: ", ") + ".",
                    details: [.init(key: "field", value: "command")]
                )
            }
            try await runCommand(command: "screen-reader.do", json: common.json) { environment, output in
                let selected = try await selectDevice(explicitDeviceID: common.device, environment: environment, output: output)
                let receipt = try await environment.screenReader.command(selected.deviceID, command)
                try output.success(
                    command: "screen-reader.do",
                    payload: receipt,
                    json: common.json,
                    human: screenReaderReceiptDescription(receipt)
                )
            }
        }
    }

    struct Move: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "move",
            abstract: "Move the reader's cursor to an element (tree id or accessibility identifier) or a point."
        )
        @Option(name: .long, help: "The accessibility tree's id (e12) or an accessibility identifier.") var element: String?
        @Option(name: .long, help: "Normalized x (0...1); with --y.") var x: Double?
        @Option(name: .long, help: "Normalized y (0...1); with --x.") var y: Double?
        @OptionGroup var common: Common

        mutating func run() async throws {
            let common = common
            let target: ScreenReaderCursorTarget
            switch (element, x, y) {
            case let (id?, nil, nil): target = .element(id: id)
            case let (nil, x?, y?): target = .point(try NormalizedPoint(x: x, y: y))
            default:
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Give either --element or both --x and --y.",
                    details: [.init(key: "field", value: "moveTo")]
                )
            }
            try await runCommand(command: "screen-reader.move", json: common.json) { environment, output in
                let selected = try await selectDevice(explicitDeviceID: common.device, environment: environment, output: output)
                let receipt = try await environment.screenReader.move(selected.deviceID, target)
                try output.success(
                    command: "screen-reader.move",
                    payload: receipt,
                    json: common.json,
                    human: screenReaderReceiptDescription(receipt)
                )
            }
        }
    }

    struct Read: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "read",
            abstract: "Read the reader's cursor, its speech, or the app's announcements."
        )
        @Argument(help: "cursor, speech or announcements.") var what: String
        @Option(name: .long, help: "Only what came after this mark (the `next` of the previous read).") var since: UInt64?
        @OptionGroup var common: Common

        mutating func run() async throws {
            let common = common
            let since = since
            guard let kind = ScreenReaderReadKind(rawValue: what) else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Read cursor, speech or announcements.",
                    details: [.init(key: "field", value: "read")]
                )
            }
            try await runCommand(command: "screen-reader.read", json: common.json) { environment, output in
                let selected = try await selectDevice(explicitDeviceID: common.device, environment: environment, output: output)
                let result = try await environment.screenReader.read(selected.deviceID, kind, since)
                try output.success(
                    command: "screen-reader.read",
                    payload: result,
                    json: common.json,
                    human: screenReaderReadDescription(result)
                )
            }
        }
    }
}

private func runState(
    _ common: ScreenReaderCommandGroup.Common,
    enabled: Bool?,
    command: String,
    confirm: Bool = false
) async throws {
    try await runCommand(command: command, json: common.json) { environment, output in
        let selected = try await selectDevice(explicitDeviceID: common.device, environment: environment, output: output)
        let result = try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
            try await environment.screenReader.state(selected.deviceID, enabled)
        }
        try output.success(
            command: command,
            payload: result,
            json: common.json,
            human: result.state.summary
        )
    }
}

/// "VoiceOver speech rate 50% (0-100%, default 50%)".
func screenReaderSpeechRateDescription(_ rate: ScreenReaderSpeechRate, state: ScreenReaderState) -> String {
    let range = rate.with(rate.minimum).summary + " to " + rate.with(rate.maximum).summary
    return "\(state.displayName) speech rate \(rate.summary) (\(range), default \(rate.with(rate.defaultValue).summary))"
}

/// A rate as typed: a number, optionally ending in "%" (percent) or "x"/"×" (multiplier). The
/// suffix is never converted: it must match the reader's own scale.
func parseSpeechRate(_ text: String) throws -> (value: Double, scale: ScreenReaderSpeechRateScale?) {
    var trimmed = text.trimmingCharacters(in: .whitespaces)
    var scale: ScreenReaderSpeechRateScale?
    if let last = trimmed.last, "%xX×".contains(last) {
        scale = last == "%" ? .percent : .multiplier
        trimmed.removeLast()
    }
    guard let value = Double(trimmed.replacingOccurrences(of: ",", with: ".")), value.isFinite else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "The speech rate '\(text)' is not a number. Example: 60 (VoiceOver) or 1.5 (TalkBack).",
            details: [.init(key: "field", value: "speechRate")]
        )
    }
    return (value, scale)
}

func screenReaderReceiptDescription(_ receipt: ScreenReaderCommandResult) -> String {
    var lines = ["\(receipt.command?.rawValue ?? "move") via \(receipt.path.rawValue) "
        + "in \(Int(receipt.elapsedMilliseconds.rounded())) ms"]
    if let cursor = receipt.cursor {
        lines.append("cursor: " + [cursor.label, cursor.elementID].compactMap { $0 }.joined(separator: " · "))
        if let rotor = cursor.rotor { lines.append("rotor: \(rotor)") }
    }
    lines += receipt.utterances.map { "said: \($0.summaryText)" }
    if let warning = receipt.noEffectWarning { lines.append("warning: \(warning)") }
    return lines.joined(separator: "\n")
}

func screenReaderReadDescription(_ result: ScreenReaderReadResult) -> String {
    switch result.read {
    case .cursor:
        guard let cursor = result.cursor else { return "No element under the reader's focus." }
        return [cursor.label, cursor.elementID].compactMap { $0 }.joined(separator: " · ")
            + (cursor.rotor.map { "\nrotor: \($0)" } ?? "")
    case .speech:
        let lines = (result.utterances ?? []).map { utterance in
            "[\(utterance.mark)]\(utterance.group.map { " \($0)" } ?? ""): \(utterance.summaryText)"
        }
        return (lines.isEmpty ? ["Nothing spoken."] : lines).joined(separator: "\n")
            + (result.next.map { "\nnext: \($0)" } ?? "")
    case .announcements:
        let lines = (result.announcements ?? []).map {
            "[\($0.mark)] \($0.kind)\($0.priority.map { " · \($0)" } ?? ""): \($0.text)"
        }
        return (lines.isEmpty ? ["No announcements."] : lines).joined(separator: "\n")
            + (result.next.map { "\nnext: \($0)" } ?? "")
    }
}
