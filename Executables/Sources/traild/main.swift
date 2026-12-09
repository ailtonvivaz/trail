import Foundation
import TrailDaemon

await TrailDaemonBootstrap.runProcess(
    arguments: Array(CommandLine.arguments.dropFirst()),
    environment: ProcessInfo.processInfo.environment
)
