import Logging
import TrailLogging
import MCP
import ServiceLifecycle
import TrailClient

/// Runs Trail's MCP server over the SDK's standard-input/standard-output transport.
///
/// Constructing the service is side-effect free. In particular, it does not discover devices
/// or start the Trail daemon; those operations remain lazy inside `TrailClient` tool calls (the
/// server reads the daemon's toolsets when it starts, not here).
public struct TrailMCPService: Sendable {
    private let server: any TrailMCPServing
    private let transport: any Transport
    private let logger: TrailLogger
    private let libraryLogger: Logging.Logger

    public init(
        client: TrailClient,
        environment: [String: String],
        selection: TrailMCPToolSelection = .default,
        maximumConcurrentToolCalls: Int = TrailMCPConfiguration.defaultMaximumConcurrentToolCalls
    ) throws {
        let logger = TrailLogger(.mcp, "server")
        // The MCP SDK and the service group log through swift-log; the process bridges it into
        // Trail's log (`vendor.mcp`).
        let libraryLogger = Logging.Logger(label: "mcp")

        // The whole catalog goes to the server, which publishes the toolsets of the selection (or the
        // daemon's, read when the server starts) and follows their changes.
        let catalog = TrailMCPToolCatalog.current(
            client: client,
            environmentDeviceID: environment["TRAIL_DEVICE"],
            logger: logger
        )
        try TrailMCPToolCatalog.validate(selection, in: catalog)
        self.server = TrailMCPServer(
            catalog: catalog,
            selection: selection,
            stateClient: client,
            version: "development",
            maximumConcurrentToolCalls: maximumConcurrentToolCalls,
            logger: logger,
            clientNamed: { clientInfoName in
                // The mirror shows who drives the device: the agent behind this MCP server.
                client.setClientName(ClientIdentityDetector.mcpDisplayName(clientInfoName: clientInfoName))
            }
        )
        self.transport = TrailMCPClientCompatibilityTransport(
            base: StdioTransport(logger: libraryLogger),
            logger: logger,
            libraryLogger: libraryLogger
        )
        self.logger = logger
        self.libraryLogger = libraryLogger
    }

    init(
        server: any TrailMCPServing,
        transport: any Transport,
        logger: TrailLogger
    ) {
        self.libraryLogger = Logging.Logger(label: "mcp")
        self.server = server
        self.transport = transport
        self.logger = logger
    }

    /// Runs until stdin reaches EOF, the task is cancelled, or SIGINT/SIGTERM requests a
    /// graceful shutdown.
    public func runStdio() async throws {
        let managedService = TrailMCPManagedService(
            server: server,
            transport: transport,
            logger: logger
        )
        let serviceConfiguration = ServiceGroupConfiguration.ServiceConfiguration(
            service: managedService,
            successTerminationBehavior: .ignore,
            failureTerminationBehavior: .cancelGroup,
            serviceName: "TrailMCP"
        )
        let group = ServiceGroup(
            configuration: ServiceGroupConfiguration(
                services: [serviceConfiguration],
                gracefulShutdownSignals: [.sigint, .sigterm],
                logger: libraryLogger
            )
        )

        try await group.run()
    }
}

protocol TrailMCPServing: Sendable {
    func start(transport: any Transport) async throws
    func stop() async
    func waitUntilCompleted() async
}

extension TrailMCPServer: TrailMCPServing {}

private struct TrailMCPManagedService: Service {
    private enum Terminal: Sendable {
        case serverCompleted
        case shutdownRequested
    }

    let server: any TrailMCPServing
    let transport: any Transport
    let logger: TrailLogger

    func run() async throws {
        do {
            try await server.start(transport: transport)
        } catch {
            await server.stop()
            throw error
        }

        await withTaskGroup(of: Terminal.self) { group in
            group.addTask {
                await server.waitUntilCompleted()
                return .serverCompleted
            }
            group.addTask {
                do {
                    try await gracefulShutdown()
                } catch is CancellationError {
                    // Task cancellation is a requested terminal condition after successful start.
                } catch {
                    // `gracefulShutdown()` currently only documents CancellationError. Treat any
                    // future terminal error as shutdown without exposing it on MCP stdout.
                    logger.debug(
                        "Graceful shutdown observer ended with an unexpected error",
                        ["error": .error(error)]
                    )
                }
                return .shutdownRequested
            }

            _ = await group.next()
            await server.stop()
            group.cancelAll()
        }
    }
}
