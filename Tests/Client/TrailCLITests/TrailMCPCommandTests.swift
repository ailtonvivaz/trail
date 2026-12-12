import Darwin
import Foundation
import Synchronization
import Testing
import TrailClient
import TrailMCP

@testable import TrailCommandLine

@Suite("Trail CLI MCP subprocess")
struct TrailMCPCommandTests {
    @Test("mcp is a first-class async subcommand")
    func commandSurface() async throws {
        let command = try await TrailCommand.asyncParseAsRoot(["mcp"])
        let mcp = try #require(command as? MCPCommand.Serve)
        #expect(mcp.selection.toolsetNames.isEmpty)
        #expect(mcp.selection.toolNames.isEmpty)
        #expect(mcp.maximumConcurrentCalls == 8)
    }

    @Test("mcp with only a toolset still routes to serve, as registered integrations call it")
    func defaultSubcommandRouting() async throws {
        let command = try await TrailCommand.asyncParseAsRoot(["mcp", "--toolset", "basic"])
        let serve = try #require(command as? MCPCommand.Serve)
        #expect(serve.selection.toolsetNames == ["basic"])
    }

    @Test("mcp catalog parses selection and json")
    func catalogParsing() async throws {
        let command = try await TrailCommand.asyncParseAsRoot([
            "mcp", "catalog", "--toolset", "basic", "--json",
        ])
        let catalog = try #require(command as? MCPCommand.Catalog)
        #expect(catalog.selection.toolsetNames == ["basic"])
        #expect(catalog.json)
    }

    @Test("mcp catalog --json prints the report in the result envelope without a daemon")
    func catalogJSON() async throws {
        let output = try await runTrailMCPCatalog(["--toolset", "basic", "--json"])
        let envelope = try #require(
            JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
        )
        #expect(envelope["command"] as? String == "mcp.catalog")
        #expect(envelope["status"] as? String == "success")
        let report = try #require(envelope["data"] as? [String: Any])
        let tools = try #require(report["tools"] as? [[String: Any]])
        #expect(tools.count == 36)
        #expect(report["toolCount"] as? Int == 36)
    }

    @Test("mcp catalog human output has one row per tool and the totals")
    func catalogHuman() async throws {
        let output = try await runTrailMCPCatalog(["--toolset", "basic"])
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.first?.hasPrefix("tool\tvisible") == true)
        #expect(output.contains("tools: 36"))
        #expect(output.contains("instructions: "))
    }

    @Test("mcp parses toolsets, exact tools, and concurrency")
    func toolsetCommandSurface() async throws {
        let command = try await TrailCommand.asyncParseAsRoot([
            "mcp",
            "--toolset", "device",
            "--toolset", "network",
            "--tool", "get_logs",
            "--max-concurrent-calls", "3",
        ])
        let mcp = try #require(command as? MCPCommand.Serve)

        #expect(mcp.selection.toolsetNames == ["device", "network"])
        #expect(mcp.selection.toolNames == ["get_logs"])
        #expect(mcp.maximumConcurrentCalls == 3)
    }

    @Test("mcp client identity is explicit and recognizable")
    func clientIdentity() {
        let client = MCPCommand.makeClient(environment: [:])

        #expect(client.clientKind == .mcp)
        #expect(client.clientInstanceID.hasPrefix("mcp-"))
        #expect(client.clientInstanceID.count > "mcp-".count)
    }

    @Test(
        "stdio publishes the closed tool catalog and EOF exits successfully",
        .timeLimit(.minutes(1))
    )
    func stdioHandshakeAndEOF() throws {
        let syntheticSecret = "synthetic-token-must-not-leak-7d4b6e2a"
        let subprocess = try MCPSubprocess.start(arguments: ["--toolset", "all"])
        defer { subprocess.stopAfterTestIfNeeded() }

        let responses = try subprocess.completeHandshake()
        assertInitializeResponse(responses.initialize)
        try assertToolsListResponse(responses.toolsList)
        let toolError = try subprocess.callTrailCameraWithForbiddenToken(syntheticSecret)
        try assertNormalMCPToolError(toolError, excluding: syntheticSecret)

        try subprocess.closeStandardInput()
        let termination = try subprocess.waitForExit()

        #expect(termination.reason == .exit)
        #expect(termination.status == 0)
        try assertPureJSONRPC(subprocess.standardOutputLines)
        #expect(subprocess.standardOutputRemainder.isEmpty)
        #expect(!subprocess.standardOutputText.contains(syntheticSecret))
        #expect(!subprocess.standardErrorText.contains(syntheticSecret))
    }

    @Test(
        "stdio signals stop gracefully with a bounded exit",
        .timeLimit(.minutes(1)),
        arguments: MCPSubprocessSignal.allCases
    )
    func gracefulSignal(signal: MCPSubprocessSignal) throws {
        let subprocess = try MCPSubprocess.start(arguments: ["--toolset", "all"])
        defer { subprocess.stopAfterTestIfNeeded() }

        // The catalog over stdio is pinned once, by `stdioHandshakeAndEOF`.
        assertInitializeResponse(try subprocess.completeInitialize())

        try subprocess.send(signal)
        let termination = try subprocess.waitForExit()

        #expect(termination.reason == .exit)
        #expect(termination.status == 0)
        try assertPureJSONRPC(subprocess.standardOutputLines)
        #expect(subprocess.standardOutputRemainder.isEmpty)
    }
}

private func assertInitializeResponse(_ response: [String: Any]) {
    #expect(response["jsonrpc"] as? String == "2.0")
    #expect(response["id"] as? Int == 1)
    let result = response["result"] as? [String: Any]
    #expect(result?["protocolVersion"] as? String == "2025-11-25")
    let serverInfo = result?["serverInfo"] as? [String: Any]
    #expect(serverInfo?["name"] as? String == "trail")
}

private func assertToolsListResponse(_ response: [String: Any]) throws {
    #expect(response["jsonrpc"] as? String == "2.0")
    #expect(response["id"] as? Int == 2)
    let result = try #require(response["result"] as? [String: Any])
    let tools = try #require(result["tools"] as? [[String: Any]])
    let expectedNames = [
        "list_devices",
        "start_device",
        "stop_device",
        "get_device_model",
        "list_sessions",
        "probe_session",
        "get_screen",
        "take_screenshot",
        "snapshot",
        "tap",
        "double_tap",
        "long_press",
        "swipe",
        "drag",
        "pinch",
        "type_text",
        "fill",
        "clear_text",
        "press_key",
        "press_button",
        "go_home",
        "go_back",
        "open_app_switcher",
        "shake",
        "wait_for_screen_change",
        "wait_for_settled",
        "wait_for_element",
        "probe_stream",
        "get_fold",
        "set_fold",
        "rotate_device",
        "get_rotation_lock",
        "set_rotation_lock",
        "scroll",
        "get_command_link",
        "set_command_link",
        "show_device",
        "get_device_frame",
        "repair_device_frame",
        "connect_device",
        "disconnect_device",
        "restart_adb_server",
        "forget_device",
        "delete_device",
        "use_device",
        "release_device",
        "take_over_device",
        "get_device_control",
        "release_device_control",
        "get_device_preferences",
        "set_device_preferences",
        "list_captures",
        "get_capture",
        "capture_screen",
        "transfer_capture",
        "delete_capture",
        "list_crashes",
        "get_crash",
        "list_apps",
        "get_app",
        "launch_app",
        "terminate_app",
        "install_app",
        "open_url",
        "select_app",
        "erase_app",
        "export_app",
        "get_daemon_status",
        "get_remote_access",
        "disable_remote_access",
        "remove_remote_client",
        "run_doctor",
        "export_diagnostics",
        "get_quit_settings",
        "set_quit_settings",
        "get_capture_settings",
        "set_capture_settings",
        "get_platform_setup",
        "start_platform_setup",
        "cancel_platform_setup",
        "list_capabilities",
        "list_toolsets",
        "set_toolsets",
        "get_logs",
        "export_logs",
        "sample_performance",
        "get_app_data",
        "list_deep_links",
        "save_deep_link",
        "delete_deep_link",
        "get_accessibility_tree",
        "get_accessibility_settings",
        "set_accessibility_settings",
        "restart_accessibility_service",
        "get_location",
        "set_location",
        "save_location_place",
        "delete_location_place",
        "control_location_trip",
        "list_permissions",
        "set_permission",
        "reset_permissions",
        "get_simulator_services",
        "set_simulator_services",
        "restore_simulator_services",
        "get_biometrics",
        "set_biometric_enrollment",
        "respond_biometric_prompt",
        "get_screen_reader",
        "set_screen_reader",
        "perform_screen_reader_action",
        "get_clipboard",
        "set_clipboard",
        "get_scenario",
        "run_scenario",
        "cancel_scenario",
        "get_regional_settings",
        "set_regional_settings",
        "get_network_proxy",
        "set_network_proxy",
        "get_network_traffic",
        "set_network_traffic",
        "list_network_flows",
        "get_network_condition",
        "set_network_condition",
        "export_network_flows",
        "get_react_native",
        "connect_react_native",
        "get_camera",
        "set_camera_source",
        "reset_camera_runtime",
        "confirm_camera_active",
        "wait_for_state_change",
    ]
    let names = try tools.map { tool in
        try #require(tool["name"] as? String)
    }

    #expect(tools.count == expectedNames.count)
    #expect(names == expectedNames)
    #expect(Set(names).count == expectedNames.count)

    for tool in tools {
        for schemaKey in ["inputSchema", "outputSchema"] {
            let schema = try #require(tool[schemaKey] as? [String: Any])
            #expect(
                schema["$schema"] as? String
                    == "https://json-schema.org/draft/2020-12/schema"
            )
            #expect(assertClosedObjectSchemas(in: schema) > 0)
        }
    }
}

private func assertNormalMCPToolError(
    _ response: [String: Any],
    excluding secret: String
) throws {
    #expect(response["jsonrpc"] as? String == "2.0")
    #expect(response["id"] as? Int == 3)
    #expect(response["error"] == nil)
    let result = try #require(response["result"] as? [String: Any])
    #expect(result["isError"] as? Bool == true)
    #expect(result["structuredContent"] == nil)
    let content = try #require(result["content"] as? [[String: Any]])
    let text = content.compactMap { item -> String? in
        guard item["type"] as? String == "text" else { return nil }
        return item["text"] as? String
    }.joined(separator: "\n")
    #expect(text.contains(#""code":"invalid_argument""#))
    #expect(!text.contains(secret))
}

private func assertClosedObjectSchemas(in value: Any) -> Int {
    if let object = value as? [String: Any] {
        var objectSchemaCount = 0
        if object["type"] as? String == "object" {
            let isCompositionRoot = object["properties"] == nil
                && (object["oneOf"] != nil || object["anyOf"] != nil || object["allOf"] != nil)
            if !isCompositionRoot {
                #expect(object["additionalProperties"] as? Bool == false)
            }
            objectSchemaCount += 1
        }
        for nestedValue in object.values {
            objectSchemaCount += assertClosedObjectSchemas(in: nestedValue)
        }
        return objectSchemaCount
    }
    if let array = value as? [Any] {
        return array.reduce(into: 0) { count, nestedValue in
            count += assertClosedObjectSchemas(in: nestedValue)
        }
    }
    return 0
}

private func assertPureJSONRPC(_ lines: [String]) throws {
    #expect(!lines.isEmpty)
    for line in lines {
        let message = try decodeJSONObject(line)
        #expect(message["jsonrpc"] as? String == "2.0")
        #expect(message["schemaVersion"] == nil)
        #expect(message["command"] == nil)
        #expect(message["status"] == nil)
    }
}

enum MCPSubprocessSignal: CaseIterable, Sendable, CustomTestStringConvertible {
    case interrupt
    case terminate

    var rawValue: Int32 {
        switch self {
        case .interrupt:
            SIGINT
        case .terminate:
            SIGTERM
        }
    }

    var testDescription: String {
        switch self {
        case .interrupt:
            "SIGINT"
        case .terminate:
            "SIGTERM"
        }
    }
}

private final class MCPSubprocess: @unchecked Sendable {
    struct Responses {
        let initialize: [String: Any]
        let toolsList: [String: Any]
    }

    struct Termination {
        let reason: Process.TerminationReason
        let status: Int32
    }

    private static let operationTimeout: DispatchTimeInterval = .seconds(5)
    private static let forcedExitTimeout: DispatchTimeInterval = .seconds(1)

    private let process: Process
    private let standardInput: Pipe
    private let standardOutput: ProcessLineCollector
    private let standardError: ProcessLineCollector
    private let exitSemaphore: DispatchSemaphore
    private let isolatedHome: URL
    private let inputClosed = Mutex(false)

    private init(
        process: Process,
        standardInput: Pipe,
        standardOutput: ProcessLineCollector,
        standardError: ProcessLineCollector,
        exitSemaphore: DispatchSemaphore,
        isolatedHome: URL
    ) {
        self.process = process
        self.standardInput = standardInput
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.exitSemaphore = exitSemaphore
        self.isolatedHome = isolatedHome
    }

    static func start(arguments: [String] = []) throws -> MCPSubprocess {
        let process = Process()
        let standardInput = Pipe()
        let standardOutputPipe = Pipe()
        let standardErrorPipe = Pipe()
        let standardOutput = ProcessLineCollector()
        let standardError = ProcessLineCollector()
        let exitSemaphore = DispatchSemaphore(value: 0)

        process.executableURL = try trailExecutableURL()
        process.arguments = ["mcp"] + arguments
        process.standardInput = standardInput
        process.standardOutput = standardOutputPipe
        process.standardError = standardErrorPipe

        let isolatedHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-mcp-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: isolatedHome,
            withIntermediateDirectories: true
        )
        var environment = ProcessInfo.processInfo.environment
        environment["TRAIL_HOME"] = isolatedHome.path
        process.environment = environment

        standardOutputPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                standardOutput.finish()
            } else {
                standardOutput.append(data)
            }
        }
        standardErrorPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                standardError.finish()
            } else {
                standardError.append(data)
            }
        }
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        let subprocess = MCPSubprocess(
            process: process,
            standardInput: standardInput,
            standardOutput: standardOutput,
            standardError: standardError,
            exitSemaphore: exitSemaphore,
            isolatedHome: isolatedHome
        )
        do {
            try process.run()
            return subprocess
        } catch {
            standardOutputPipe.fileHandleForReading.readabilityHandler = nil
            standardErrorPipe.fileHandleForReading.readabilityHandler = nil
            do {
                try FileManager.default.removeItem(at: isolatedHome)
            } catch {
                Issue.record(
                    "Could not remove isolated Trail home \(isolatedHome.path): \(error)"
                )
            }
            throw error
        }
    }

    var standardOutputLines: [String] { standardOutput.allLines }
    var standardOutputRemainder: Data { standardOutput.remainder }
    var standardOutputText: String { standardOutput.text }
    var standardErrorText: String { standardError.text }

    /// `initialize` and `notifications/initialized` only: enough to prove a live server. The
    /// `tools/list` that `completeHandshake` adds costs seconds in a debug build.
    func completeInitialize() throws -> [String: Any] {
        try send([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": [
                    "name": "trail-cli-tests",
                    "version": "test",
                ],
            ],
        ])
        let initialize = try readJSONObject()

        try send([
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
            "params": [:],
        ])
        return initialize
    }

    func completeHandshake() throws -> Responses {
        let initialize = try completeInitialize()
        try send([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
            "params": [:],
        ])
        let toolsList = try readJSONObject()
        return Responses(initialize: initialize, toolsList: toolsList)
    }

    func callTrailCameraWithForbiddenToken(_ token: String) throws -> [String: Any] {
        try send([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": [
                "name": "get_camera",
                "arguments": [
                    "operation": "describe",
                    "token": token,
                ],
            ],
        ])
        return try readJSONObject()
    }

    func closeStandardInput() throws {
        let shouldClose = inputClosed.withLock { closed in
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldClose {
            try standardInput.fileHandleForWriting.close()
        }
    }

    func send(_ signal: MCPSubprocessSignal) throws {
        guard Darwin.kill(process.processIdentifier, signal.rawValue) == 0 else {
            throw MCPSubprocessError.signalFailed(signal.testDescription, errno)
        }
    }

    func waitForExit() throws -> Termination {
        let deadline = DispatchTime.now() + Self.operationTimeout
        guard exitSemaphore.wait(timeout: deadline) == .success else {
            forceStop()
            throw MCPSubprocessError.timedOut("waiting for trail mcp to exit")
        }
        try standardOutput.waitForEOF(deadline: deadline, streamName: "stdout")
        try standardError.waitForEOF(deadline: deadline, streamName: "stderr")
        return Termination(
            reason: process.terminationReason,
            status: process.terminationStatus
        )
    }

    func stopAfterTestIfNeeded() {
        if process.isRunning {
            forceStop()
        }
        do {
            try FileManager.default.removeItem(at: isolatedHome)
        } catch {
            Issue.record("Could not remove isolated Trail home \(isolatedHome.path): \(error)")
        }
    }

    private func send(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        try standardInput.fileHandleForWriting.write(contentsOf: data)
    }

    private func readJSONObject() throws -> [String: Any] {
        let line = try standardOutput.nextLine(timeout: Self.operationTimeout)
        return try decodeJSONObject(line)
    }

    private func forceStop() {
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
        _ = exitSemaphore.wait(timeout: .now() + Self.forcedExitTimeout)
    }
}

private final class ProcessLineCollector: @unchecked Sendable {
    private struct State: Sendable {
        var contents = Data()
        var pending = Data()
        var queuedLines: [String] = []
        var allLines: [String] = []
        var reachedEOF = false
    }

    private let state = Mutex(State())
    private let lineSemaphore = DispatchSemaphore(value: 0)
    private let eofSemaphore = DispatchSemaphore(value: 0)

    var allLines: [String] { state.withLock { $0.allLines } }
    var remainder: Data { state.withLock { $0.pending } }
    var text: String { state.withLock { String(decoding: $0.contents, as: UTF8.self) } }

    func append(_ data: Data) {
        let completedLineCount = state.withLock { state in
            state.contents.append(data)
            state.pending.append(data)
            var count = 0
            while let newlineIndex = state.pending.firstIndex(of: 0x0A) {
                let lineData = state.pending[..<newlineIndex]
                state.pending.removeSubrange(state.pending.startIndex...newlineIndex)
                let line = String(decoding: lineData, as: UTF8.self)
                state.queuedLines.append(line)
                state.allLines.append(line)
                count += 1
            }
            return count
        }
        for _ in 0..<completedLineCount {
            lineSemaphore.signal()
        }
    }

    func finish() {
        let shouldSignal = state.withLock { state in
            guard !state.reachedEOF else { return false }
            state.reachedEOF = true
            return true
        }
        if shouldSignal {
            eofSemaphore.signal()
        }
    }

    func waitForEOF(deadline: DispatchTime, streamName: String) throws {
        if state.withLock({ $0.reachedEOF }) {
            return
        }
        guard eofSemaphore.wait(timeout: deadline) == .success else {
            throw MCPSubprocessError.timedOut("waiting for trail mcp \(streamName) EOF")
        }
    }

    func nextLine(timeout: DispatchTimeInterval) throws -> String {
        guard lineSemaphore.wait(timeout: .now() + timeout) == .success else {
            throw MCPSubprocessError.timedOut("waiting for one JSON-RPC stdout line")
        }
        return try state.withLock { state in
            guard !state.queuedLines.isEmpty else {
                throw MCPSubprocessError.missingSignaledLine
            }
            return state.queuedLines.removeFirst()
        }
    }
}

private enum MCPSubprocessError: Error, CustomStringConvertible {
    case executableNotFound(startingAt: String)
    case invalidJSON(String)
    case missingSignaledLine
    case signalFailed(String, Int32)
    case timedOut(String)

    var description: String {
        switch self {
        case .executableNotFound(let path):
            "Could not find the built trail executable above \(path)."
        case .invalidJSON(let line):
            "Expected one JSON-RPC object, received: \(line)"
        case .missingSignaledLine:
            "The stdout collector signaled a line without retaining it."
        case .signalFailed(let signal, let code):
            "Could not send \(signal) to trail mcp (errno \(code))."
        case .timedOut(let operation):
            "Timed out \(operation)."
        }
    }
}

private func trailExecutableURL() throws -> URL {
    let startingURLs =
        CommandLine.arguments
        .filter { $0.hasPrefix("/") }
        .map { URL(fileURLWithPath: $0).standardizedFileURL }
        + [Bundle.main.bundleURL.standardizedFileURL]

    for startingURL in startingURLs {
        var directory = startingURL
        for _ in 0..<8 {
            let candidate = directory.appendingPathComponent("trail", isDirectory: false)
            if isExecutableFile(candidate) {
                return candidate
            }
            let parent = directory.deletingLastPathComponent()
            guard parent != directory else { break }
            directory = parent
        }
    }

    // `trail` is built by its own package (`swift build --package-path Executables`, as CI does), whose
    // products sit beside neither the test bundle nor the runner: look there too.
    let executablesBuild = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Executables/.build", isDirectory: true)
    for products in ["out/Products/Debug", "debug", "out/Products/Release", "release"] {
        let candidate = executablesBuild.appendingPathComponent("\(products)/trail", isDirectory: false)
        if isExecutableFile(candidate) {
            return candidate
        }
    }

    throw MCPSubprocessError.executableNotFound(
        startingAt: startingURLs.map(\.path).joined(separator: ", ")
    )
}

/// A regular file that can run. A directory named `trail` (a checkout at `…/trail/trail`) also has the
/// execute bit, and launching it fails with EACCES.
private func isExecutableFile(_ url: URL) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        && !isDirectory.boolValue
        && FileManager.default.isExecutableFile(atPath: url.path)
}

private func decodeJSONObject(_ line: String) throws -> [String: Any] {
    guard let data = line.data(using: .utf8),
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
        throw MCPSubprocessError.invalidJSON(line)
    }
    return object
}

@Suite("Trail CLI guide")
struct TrailGuideCommandTests {
    @Test("trail help <topic> reads the skill topic; other help stays ArgumentParser's")
    func helpTopicAlias() {
        #expect(TrailCLIMain.arguments(from: ["help", "recovery"]) == ["guide", "recovery"])
        #expect(TrailCLIMain.arguments(from: ["help", "devices"]) == ["help", "devices"])
        #expect(TrailCLIMain.arguments(from: ["help", "tap"]) == ["help", "tap"])
        #expect(TrailCLIMain.arguments(from: ["devices"]) == ["devices"])
    }

    @Test("every CLI command the skill names is a trail subcommand")
    func skillCommandsExist() {
        let subcommands = Set(
            TrailCommand.configuration.subcommands.map { $0.configuration.commandName ?? "" }
        )
        for file in TrailSkill.files() {
            for match in file.markdown.matches(of: /`trail ([a-z-]+)/) {
                #expect(subcommands.contains(String(match.output.1)), "\(file.path): trail \(match.output.1)")
            }
        }
    }
}

/// Runs `trail mcp catalog` as a subprocess with an isolated data directory: no daemon runs.
private func runTrailMCPCatalog(_ arguments: [String]) async throws -> String {
    let process = Process()
    let standardOutput = Pipe()
    process.executableURL = try trailExecutableURL()
    process.arguments = ["mcp", "catalog"] + arguments
    process.standardOutput = standardOutput
    process.standardError = FileHandle.nullDevice
    let isolatedHome = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-mcp-catalog-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: isolatedHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: isolatedHome) }
    var environment = ProcessInfo.processInfo.environment
    environment["TRAIL_HOME"] = isolatedHome.path
    process.environment = environment
    try process.run()
    let data = standardOutput.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    return String(decoding: data, as: UTF8.self)
}
