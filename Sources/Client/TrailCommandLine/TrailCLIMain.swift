import ArgumentParser
import Foundation
import TrailClient
import TrailLogging
import TrailMCP

/// A plain C function: `exit` may run it on any thread, so it must not carry `main`'s isolation
/// (a closure written inside `main` does, and traps when ArgumentParser exits off the main thread).
private let writeTimingReportAtExit: @convention(c) () -> Void = {
    guard let report = TrailClientTiming.shared.renderedReport() else { return }
    FileHandle.standardError.write(Data((report + "\n").utf8))
}

/// The `trail` command line. The executable only calls `main()`; everything else lives here.
public enum TrailCLIMain {
    private static let logger = TrailLogger(.cli)

    public static func main() async {
        let arguments = timingArguments(from: Array(CommandLine.arguments.dropFirst()))
        if let format = arguments.timing {
            TrailClientTiming.shared.enable(format)
        }
        TrailClientTiming.shared.markMainEntered()
        installLogging(arguments: arguments.remaining)
        // ArgumentParser exits the process itself when a command fails, so the report is written
        // on the way out rather than after `main` returns.
        atexit(writeTimingReportAtExit)
        await TrailCommand.main(self.arguments(from: arguments.remaining))
    }

    /// `--timing` and `--timing=json` work on every command, so they are read before the parser
    /// sees the line. `TRAIL_TIMING` does the same without a flag.
    /// Standard output is untouched: the report goes to standard error.
    static func timingArguments(
        from arguments: [String]
    ) -> (timing: TrailClientTiming.Format?, remaining: [String]) {
        var timing: TrailClientTiming.Format?
        var remaining: [String] = []
        var afterTerminator = false
        for argument in arguments {
            if afterTerminator {
                remaining.append(argument)
            } else if argument == "--" {
                afterTerminator = true
                remaining.append(argument)
            } else if argument == "--timing" {
                timing = .table
            } else if argument.hasPrefix("--timing="),
                let format = TrailClientTiming.format(named: String(argument.dropFirst("--timing=".count)))
            {
                timing = format
            } else {
                remaining.append(argument)
            }
        }
        return (timing, remaining)
    }

    /// Before anything can log. `trail mcp` is a server that lives as long as its client, so it
    /// keeps a file of its own; every other invocation shares `cli.log`.
    private static func installLogging(arguments: [String]) {
        let servesMCP = arguments.first == "mcp" && arguments.dropFirst().first != "catalog"
        // A terminal has no unified log in front of it: what matters to the person running the
        // command also goes to standard error (an MCP host shows it in its own log).
        TrailProcessLogging.installPlatformLog(alsoStandardErrorFrom: servesMCP ? .info : .warning)
        let configuration = TrailClientConfiguration.developmentDefault()
        TrailProcessLogging.addLogFile(
            process: servesMCP ? .mcp : .cli,
            dataDirectory: configuration.dataDirectory,
            logsDirectory: configuration.logsDirectory
        )
        // The command group, never its arguments: those can be the user's text or paths.
        let command = arguments.first { !$0.hasPrefix("-") } ?? ""
        logger.debug("Command started", ["command": .private(command)])
    }

    /// `trail help <topic>` reads a Trail skill topic, as the skill tells agents to; every other
    /// `trail help` keeps ArgumentParser's command help.
    static func arguments(from arguments: [String]) -> [String] {
        guard arguments.count == 2, arguments[0] == "help", TrailSkill.topics.contains(arguments[1])
        else { return arguments }
        return ["guide", arguments[1]]
    }
}
