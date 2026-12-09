import ArgumentParser
import Foundation
import TrailClient

struct AccessibilityCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "accessibility",
        abstract: "Inspect the VoiceOver-facing accessibility surface.",
        subcommands: [
            AccessibilityTreeCommand.self,
            AccessibilityHitTestCommand.self,
            AccessibilitySettingsCommand.self,
            AccessibilitySettingSetCommand.self,
            AccessibilitySettingsRestoreCommand.self,
            AccessibilityServiceRestartCommand.self,
        ]
    )
}

struct AccessibilitySettingsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "settings",
        abstract: "Read the device platform's accessibility settings and their current values.",
        discussion: """
        Lists only the settings the platform has (iOS has no display size; Android has no \
        reduce transparency or button shapes). Values are the platform's own steps: iOS text \
        size XS…XXXL and AX1…AX5; Android text size 0.85x…2x and display size in dpi.
        """
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Read only the three fast host-backed settings.")
    var fast = false

    @Option(name: .long, help: "Write the raw restorable snapshot to this file.")
    var snapshot: String?

    @Flag(name: .long, help: "Overwrite the snapshot file if it exists.")
    var overwrite = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "accessibility.settings", json: json) { environment, output in
            if fast, snapshot != nil {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "A restorable snapshot requires a full settings read; remove --fast."
                )
            }
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await environment.readAccessibilitySettings(
                selected.deviceID,
                fast ? .fast : .full
            )
            if let snapshot {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try environment.writeFile(
                    encoder.encode(result),
                    URL(fileURLWithPath: snapshot, relativeTo: environment.currentDirectory),
                    overwrite
                )
            }
            try output.success(
                command: "accessibility.settings",
                payload: result,
                json: json,
                human: accessibilitySettingsDescription(result)
            )
        }
    }
}

struct AccessibilitySettingSetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Apply and confirm one accessibility setting of the device."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Accessibility setting key.")
    var key: String

    @Option(name: .long, help: "One of the setting's steps, as `accessibility settings` lists them.")
    var value: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let confirm = confirmation.confirm
        try await runCommand(command: "accessibility.set", json: json) { environment, output in
            guard let parsedKey = AccessibilitySettingKey(rawValue: key) else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Unknown accessibility setting key."
                )
            }
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                try await environment.applyAccessibilitySetting(
                    selected.deviceID,
                    parsedKey,
                    value
                )
            }
            try output.success(
                command: "accessibility.set",
                payload: result,
                json: json,
                human: "\(result.current.key.rawValue)=\(result.current.value ?? "unavailable")"
            )
        }
    }
}

struct AccessibilitySettingsRestoreCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restore",
        abstract: "Restore and confirm a previously saved full settings snapshot."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Snapshot file path, or - for standard input.")
    var from: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let confirm = confirmation.confirm
        try await runCommand(command: "accessibility.restore", json: json) { environment, output in
            let data = try from == "-"
                ? environment.readStandardInput()
                : Data(contentsOf: URL(fileURLWithPath: from, relativeTo: environment.currentDirectory))
            let snapshot = try JSONDecoder().decode(AccessibilitySettingsResult.self, from: data)
            guard snapshot.mode == .full else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Only a full accessibility settings snapshot can be restored."
                )
            }
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                try await environment.restoreAccessibilitySettings(
                    selected.deviceID,
                    snapshot.settings
                )
            }
            try output.success(
                command: "accessibility.restore",
                payload: result,
                json: json,
                human: accessibilitySettingsDescription(result)
            )
        }
    }
}

struct AccessibilityServiceRestartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart-service",
        abstract: "Restart the accessibility service of a physical iPhone that went silent.",
        discussion: """
        For a device whose tree answers accessibility_service_unresponsive: kills the iPhone's \
        accessibility daemon (axauditd) and waits for it to answer again. The screen reader and the \
        Accessibility Inspector restart and the screen may be unreadable for a few seconds. Needs \
        your yes for the Session: pass --confirm after reading what the command printed. Any other \
        device fails capability_unavailable.
        """
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let confirm = confirmation.confirm
        try await runCommand(command: "accessibility.restart-service", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                try await environment.restartAccessibilityService(selected.deviceID)
            }
            try output.success(
                command: "accessibility.restart-service",
                payload: result,
                json: json,
                human: result.recovered
                    ? "Accessibility service restarted: answering again after \(result.elapsedMilliseconds) ms."
                    : "Accessibility service restarted but did not answer again within \(result.elapsedMilliseconds) ms."
            )
        }
    }
}

extension AccessibilityTreeDetail: ExpressibleByArgument {}

struct AccessibilityTreeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tree",
        abstract: "Capture the canonical accessibility tree.",
        discussion: """
        The tree the screen reader exposes, nested, with frames normalized to the screen, one \
        trait list on iOS and Android and the reader's order (readingOrder). For accessibility \
        work; to drive the app, use `trail snapshot`. --detail standard (default) collapses empty \
        wrapper groups and leaves platform names out; full keeps every group and platform name. \
        The tree is lean by default: no keyboard, nothing off screen, no status bar; --include \
        keyboard,offscreen,system brings them back (off-screen elements say which side).
        """
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "standard (default) or full.")
    var detail: AccessibilityTreeDetail = .standard

    @Option(name: .long, help: "Keep only elements of this bundle identifier or package.")
    var app: String?

    @Option(
        name: .long,
        parsing: .upToNextOption,
        help: "Layers to keep beside the lean default: keyboard, offscreen, system (comma or space separated)."
    )
    var include: [String] = []

    @Option(name: .long, help: "Write the JSON tree to this file instead of printing it.")
    var output: String?

    @Flag(name: .long, help: "Overwrite the output file if it exists.")
    var overwrite = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "accessibility.tree", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await environment.captureAccessibilityTree(
                selected.deviceID,
                detail,
                app,
                try accessibilityTreeLayers(include)
            )
            if let file = self.output {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let destination = URL(fileURLWithPath: file, relativeTo: environment.currentDirectory)
                try environment.writeFile(encoder.encode(result), destination, overwrite)
                try output.success(
                    command: "accessibility.tree",
                    payload: AccessibilityTreeFileSummary(result: result, path: destination.path),
                    json: json,
                    human: accessibilityTreeFileDescription(result, path: destination.path)
                )
                return
            }
            try output.success(
                command: "accessibility.tree",
                payload: result,
                json: json,
                human: accessibilityTreeDescription(result)
            )
        }
    }
}

/// `--include keyboard,offscreen` or `--include keyboard offscreen`.
func accessibilityTreeLayers(_ values: [String]) throws -> Set<AccessibilityTreeLayer> {
    var layers: Set<AccessibilityTreeLayer> = []
    for value in values.flatMap({ $0.split(separator: ",") }) {
        let name = value.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { continue }
        guard let layer = AccessibilityTreeLayer(rawValue: name) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Unknown layer \"\(name)\": use keyboard, offscreen or system."
            )
        }
        layers.insert(layer)
    }
    return layers
}

/// What `--output` prints: where the tree went and enough to know what it holds.
/// One line for a tree written to a file: the counts the printed header would give, so the agent
/// does not reopen the file to learn what stayed off screen or was cut.
func accessibilityTreeFileDescription(_ result: AccessibilityTreeResult, path: String) -> String {
    var line = "Wrote \(result.elementCount) accessibility elements"
    if let offscreen = result.offscreenElements, offscreen > 0 { line += " (\(offscreen) off screen)" }
    if let truncation = result.truncation { line += ", truncated: \(truncation)" }
    return line + " to \(path)."
}

struct AccessibilityTreeFileSummary: Codable, Sendable {
    let deviceID: String
    let generation: UInt64
    let platform: String
    let applicationID: String?
    let detail: AccessibilityTreeDetail
    let elementCount: Int
    let offscreenElements: Int?
    let truncation: String?
    let path: String

    init(result: AccessibilityTreeResult, path: String) {
        deviceID = result.deviceID
        generation = result.generation
        platform = result.platform
        applicationID = result.applicationID
        detail = result.detail
        elementCount = result.elementCount
        offscreenElements = result.offscreenElements
        truncation = result.truncation
        self.path = path
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case generation, platform, detail, elementCount, offscreenElements, truncation, path
    }
}

struct AccessibilityHitTestCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hit-test",
        abstract: "Inspect the accessibility element at one normalized screen point."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Normalized horizontal coordinate in 0...1.")
    var x: Double

    @Option(name: .long, help: "Normalized vertical coordinate in 0...1.")
    var y: Double

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "accessibility.hit-test", json: json) { environment, output in
            let point = try NormalizedPoint(x: x, y: y)
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await environment.accessibilityHitTest(selected.deviceID, point)
            try output.success(
                command: "accessibility.hit-test",
                payload: result,
                json: json,
                human: result.node.map(accessibilityNodeDescription) ?? "No accessibility element."
            )
        }
    }
}

private func accessibilityTreeDescription(_ result: AccessibilityTreeResult) -> String {
    var lines: [String] = []
    var header = "\(result.platform) \(result.applicationID ?? "unknown app") elements=\(result.elementCount)"
    if let collapsed = result.collapsedElements { header += " collapsed=\(collapsed)" }
    if let offscreen = result.offscreenElements { header += " offscreen=\(offscreen)" }
    if let keyboard = result.keyboardElements { header += " keyboard=\(keyboard)" }
    if let system = result.systemElements { header += " system=\(system)" }
    if let filter = result.filter { header += " excluded=\(filter.excludedElements)" }
    if let truncation = result.truncation { header += " truncated=\(truncation)" }
    lines.append(header)
    func visit(_ element: AccessibilityTreeElement, depth: Int) {
        lines.append(String(repeating: "  ", count: depth) + accessibilityElementDescription(element))
        element.children.forEach { visit($0, depth: depth + 1) }
    }
    result.elements.forEach { visit($0, depth: 0) }
    return lines.joined(separator: "\n")
}

/// `[e12 #3] switch label="Wi-Fi" value="1" [checkable checked]`: `#n` is the reading order.
private func accessibilityElementDescription(_ element: AccessibilityTreeElement) -> String {
    let order = element.readingOrder.map { " #\($0)" } ?? ""
    let label = element.label.map { " label=\($0.debugDescription)" } ?? ""
    let identifier = element.identifier.map { " id=\($0.debugDescription)" } ?? ""
    let value = element.value.map { " value=\($0.debugDescription)" } ?? ""
    let hint = element.hint.map { " hint=\($0.debugDescription)" } ?? ""
    let app = element.applicationID.map { " app=\($0)" } ?? ""
    let covered = element.coveredBy.map { " covered-by=\($0)" } ?? ""
    let traits = element.traits.isEmpty ? "" : " [\(element.traits.joined(separator: " "))]"
    return "[\(element.id)\(order)] \(element.role.rawValue)\(label)\(identifier)\(value)\(hint)\(traits)\(app)\(covered)"
}

private func accessibilityNodeDescription(_ node: AccessibilityNode) -> String {
    let role = node.role ?? "unknown"
    let label = node.label.map { " label=\($0.debugDescription)" } ?? ""
    let identifier = node.identifier.map { " id=\($0.debugDescription)" } ?? ""
    let value = node.value.map { " value=\($0.debugDescription)" } ?? ""
    let secure = node.secure ? " secure=true" : ""
    let flags = semanticFlagsDescription(
        heading: node.heading,
        checkable: node.checkable,
        checked: node.checked
    )
    return "[\(node.index)] \(role)\(label)\(identifier)\(value)\(secure)\(flags)"
}

/// ` [heading checked]`-style suffix. Only positive observations are printed: an unobserved flag
/// and an observed `false` read the same in a human line, and the JSON output keeps the difference.
func semanticFlagsDescription(heading: Bool?, checkable: Bool?, checked: Bool?) -> String {
    var tags: [String] = []
    if heading == true { tags.append("heading") }
    if checkable == true {
        switch checked {
        case true?: tags.append("checked")
        case false?: tags.append("unchecked")
        case nil: tags.append("checkable")
        }
    }
    return tags.isEmpty ? "" : " [\(tags.joined(separator: " "))]"
}

private func accessibilitySettingsDescription(_ result: AccessibilitySettingsResult) -> String {
    result.settings.map { state in
        if let value = state.value {
            guard let descriptor = result.catalog.first(where: { $0.key == state.key }),
                  descriptor.kind == .choice
            else { return "\(state.key.rawValue)=\(value)" }
            return "\(state.key.rawValue)=\(value) values=\(descriptor.acceptedValues.joined(separator: ","))"
        }
        return "\(state.key.rawValue)=unavailable reason=\(state.reason ?? "unknown")"
    }.joined(separator: "\n")
}
