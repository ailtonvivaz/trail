import Foundation
import Testing
@testable import TrailClient

@Suite struct TrailClientIdentityTests {
    private let fallback = "cli-fallback"

    @Test("A launcher names independent tasks across fresh CLI processes", arguments: ["TRAIL_SESSION_ID", "CODEX_THREAD_ID"])
    func taskIdentity(key: String) {
        func identity(_ task: String, _ process: Int32) -> TrailClientIdentity {
            ClientIdentityDetector.cli(
                environment: [key: task, "TERM_SESSION_ID": "shared"],
                parentProcesses: [.init(pid: process, executablePath: "codex")],
                fallbackInstanceID: fallback
            )
        }
        #expect(identity("first", 1) == identity("first", 2))
        #expect(identity("first", 1) != identity("second", 1))
    }

    @Test func claudeCodeSessionGivesOneIdentityForTheWholeSession() {
        let environment = ["CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "8a65f2da-77c3-4fac-9ce9-d0d995f7ca8a", "CLAUDE_PID": "79582"]
        let first = ClientIdentityDetector.cli(environment: environment, parentProcesses: [], fallbackInstanceID: "cli-a")
        let second = ClientIdentityDetector.cli(environment: environment, parentProcesses: [], fallbackInstanceID: "cli-b")
        #expect(first == second)
        #expect(first.instanceID == "cli-claude-8a65f2da-77c3-4fac-9ce9-d0d995f7ca8a")
        #expect(first.name == "Claude Code")
        #expect(first.kind == .cli)
    }

    @Test func claudeCodeWithoutSessionFallsBackToItsPid() {
        let identity = ClientIdentityDetector.cli(
            environment: ["CLAUDECODE": "1", "CLAUDE_PID": "79582"], parentProcesses: [], fallbackInstanceID: fallback)
        #expect(identity.instanceID == "cli-claude-pid-79582")
    }

    @Test func unsafeSessionIdIsNotUsed() {
        let identity = ClientIdentityDetector.cli(
            environment: ["CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "a b/../c"], parentProcesses: [], fallbackInstanceID: fallback)
        #expect(identity.instanceID == fallback)
        #expect(identity.name == nil)
    }

    @Test func agentAmongParentProcessesIsFound() {
        let chain = [
            ClientParentProcess(pid: 10, executablePath: "/bin/zsh"),
            ClientParentProcess(pid: 20, executablePath: "/opt/homebrew/bin/codex"),
        ]
        let identity = ClientIdentityDetector.cli(environment: ["TERM_PROGRAM": "ghostty"], parentProcesses: chain, fallbackInstanceID: fallback)
        #expect(identity.instanceID == "cli-codex-pid-20")
        #expect(identity.name == "Codex")
    }

    @Test func terminalNamesTheCLIWhenNoAgentDrivesIt() {
        let identity = ClientIdentityDetector.cli(
            environment: ["TERM_PROGRAM": "Apple_Terminal"],
            parentProcesses: [ClientParentProcess(pid: 10, executablePath: "/bin/zsh")],
            fallbackInstanceID: fallback)
        // Every command in the same shell is one client.
        #expect(identity.instanceID == "cli-term-pid-10")
        #expect(identity.name == "Terminal")
    }

    @Test func terminalSessionIDNamesOneClientPerSession() {
        let identity = ClientIdentityDetector.cli(
            environment: ["TERM_PROGRAM": "Apple_Terminal", "TERM_SESSION_ID": "w0t0p0:ABC-123"],
            parentProcesses: [ClientParentProcess(pid: 10, executablePath: "/bin/zsh")],
            fallbackInstanceID: fallback)
        #expect(identity.instanceID == "cli-term-w0t0p0-ABC-123")
    }

    @Test func agentRunByAnInterpreterIsFoundByItsArguments() {
        let chain = [
            ClientParentProcess(pid: 10, executablePath: "/bin/zsh"),
            ClientParentProcess(
                pid: 20,
                executablePath: "/opt/homebrew/bin/node",
                arguments: ["node", "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/gemini.js"]
            ),
        ]
        let identity = ClientIdentityDetector.cli(environment: [:], parentProcesses: chain, fallbackInstanceID: fallback)
        #expect(identity.name == "Gemini CLI")
        #expect(identity.instanceID == "cli-gemini-pid-20")
        #expect(KnownAgent.forExecutable("/x/codex-aarch64-apple-darwin")?.name == "Codex")
    }

    @Test func nothingNamesABareCLI() {
        let identity = ClientIdentityDetector.cli(environment: [:], parentProcesses: [], fallbackInstanceID: fallback)
        #expect(identity.name == nil)
    }

    @Test func mcpClientNamesMapToKnownAgents() {
        #expect(KnownAgent.forMCPClientName("claude-code")?.name == "Claude Code")
        #expect(KnownAgent.forMCPClientName(" Codex ")?.name == "Codex")
        #expect(KnownAgent.forMCPClientName("some-editor") == nil)
    }

    @Test func namesAreCleanedAndBounded() {
        #expect(TrailClientIdentity(kind: .mcp, instanceID: "x", name: "  \u{07}Claude\nCode ").name == "ClaudeCode")
        #expect(TrailClientIdentity(kind: .mcp, instanceID: "x", name: "   ").name == nil)
        let long = String(repeating: "é", count: 60)
        let bounded = TrailClientIdentity(kind: .mcp, instanceID: "x", name: long).name
        #expect((bounded?.utf8.count ?? 0) <= TrailClientIdentity.maximumNameBytes)
    }
}

@Suite struct TrailClientNameTransportTests {
    private func endpoint(_ name: String?) -> DaemonEndpoint {
        DaemonEndpoint(
            baseURL: URL(string: "http://127.0.0.1:43123")!,
            canonicalHost: "127.0.0.1:43123",
            bearerToken: "token",
            daemonBootID: "boot",
            processID: 1,
            protocolVersion: .current
        ).naming(name)
    }

    @Test func headerIsPercentEncodedUTF8() {
        #expect(TrailClientNameHeader.value(for: "Trail · lane-1") == "Trail%20%C2%B7%20lane-1")
        #expect(TrailClientNameHeader.value(for: "Claude Code") == "Claude%20Code")
        #expect(TrailClientNameHeader.value(for: nil) == nil)
        #expect(TrailClientNameHeader.value(for: "  \n ") == nil)
    }

    @Test func upgradeRequestCarriesTheNameOnlyWhenThereIsOne() {
        var named = URLRequest(url: URL(string: "ws://127.0.0.1:43123/v0/observations")!)
        TrailClientNameHeader.apply(endpoint("Codex"), to: &named)
        #expect(named.value(forHTTPHeaderField: "X-Trail-Client-Name") == "Codex")

        var anonymous = URLRequest(url: URL(string: "ws://127.0.0.1:43123/v0/observations")!)
        TrailClientNameHeader.apply(endpoint(nil), to: &anonymous)
        #expect(anonymous.value(forHTTPHeaderField: "X-Trail-Client-Name") == nil)
    }

    @Test func restMiddlewareExistsOnlyForANamedEndpoint() {
        #expect(ClientNameMiddleware(endpoint: endpoint("Codex"))?.value == "Codex")
        #expect(ClientNameMiddleware(endpoint: endpoint(nil)) == nil)
    }

    @Test func everyCopyOfAClientSeesARename() {
        let client = TrailClient(clientKind: .mcp, clientInstanceID: "mcp-1")
        let copy = client
        #expect(copy.clientName == nil)
        client.setClientName("Claude Code")
        #expect(copy.clientName == "Claude Code")
        client.setClientName("\u{0007}")
        #expect(copy.clientName == nil)
    }

    @Test func identityInitCarriesKindInstanceAndName() {
        let client = TrailClient(identity: TrailClientIdentity(kind: .cli, instanceID: "cli-claude-s1", name: "Claude Code"))
        #expect(client.clientKind == .cli)
        #expect(client.clientInstanceID == "cli-claude-s1")
        #expect(client.clientName == "Claude Code")
    }

    @Test func mcpClientInfoNamesMapToKnownAgents() {
        #expect(ClientIdentityDetector.mcpDisplayName(clientInfoName: "claude-code") == "Claude Code")
        #expect(ClientIdentityDetector.mcpDisplayName(clientInfoName: "codex-mcp-client") == "Codex")
        #expect(ClientIdentityDetector.mcpDisplayName(clientInfoName: "my-tool") == "my-tool")
        #expect(ClientIdentityDetector.mcpDisplayName(clientInfoName: "") == nil)
        #expect(ClientIdentityDetector.mcp().instanceID.hasPrefix("mcp-"))
    }
}
