import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Opaque, stable process-start identity persisted as one registry string.
struct DaemonProcessStartIdentity: Sendable, Hashable {
    enum Source: String, Sendable {
        case darwin
        case linux
    }

    let rawValue: String
    let source: Source
    let processID: Int32

    init(rawValue: String) throws {
        let components = rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard let sourceText = components.first,
              let source = Source(rawValue: String(sourceText)),
              components.count == (source == .darwin ? 4 : 3),
              let processID = Int32(components[1]),
              processID > 0
        else {
            throw DaemonInfrastructureError.invalidRegistry("invalid_process_start_identity")
        }

        let canonicalValue: String
        switch source {
        case .darwin:
            guard let seconds = UInt64(components[2]),
                  let microseconds = UInt64(components[3]),
                  microseconds < 1_000_000
            else {
                throw DaemonInfrastructureError.invalidRegistry("invalid_process_start_identity")
            }
            canonicalValue = "darwin:\(processID):\(seconds):\(microseconds)"
        case .linux:
            guard let ticks = UInt64(components[2]) else {
                throw DaemonInfrastructureError.invalidRegistry("invalid_process_start_identity")
            }
            canonicalValue = "linux:\(processID):\(ticks)"
        }
        guard rawValue == canonicalValue else {
            throw DaemonInfrastructureError.invalidRegistry("noncanonical_process_start_identity")
        }

        self.rawValue = canonicalValue
        self.source = source
        self.processID = processID
    }

    static func darwin(
        processID: Int32,
        startSeconds: UInt64,
        startMicroseconds: UInt64
    ) -> Self {
        Self(
            trustedRawValue: "darwin:\(processID):\(startSeconds):\(startMicroseconds)",
            source: .darwin,
            processID: processID
        )
    }

    // periphery:ignore - used by the Glibc branch of the process-identity probe
    static func linux(processID: Int32, startTicks: UInt64) -> Self {
        Self(
            trustedRawValue: "linux:\(processID):\(startTicks)",
            source: .linux,
            processID: processID
        )
    }

    private init(trustedRawValue: String, source: Source, processID: Int32) {
        self.rawValue = trustedRawValue
        self.source = source
        self.processID = processID
    }
}

extension DaemonProcessStartIdentity: Codable {
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(rawValue: container.decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum DaemonProcessIdentityLookup: Sendable, Equatable {
    case running(DaemonProcessStartIdentity)
    case notRunning
}

protocol DaemonProcessIdentityReading: Sendable {
    func lookup(processID: Int32) throws -> DaemonProcessIdentityLookup
}

struct SystemDaemonProcessIdentityReader: DaemonProcessIdentityReading {
    func lookup(processID: Int32) throws -> DaemonProcessIdentityLookup {
        guard processID > 0 else {
            throw DaemonInfrastructureError.processIdentityUnavailable(
                processID: processID,
                reason: "non_positive_pid"
            )
        }

#if canImport(Darwin)
        var information = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytesRead = proc_pidinfo(
            processID,
            PROC_PIDTBSDINFO,
            0,
            &information,
            expectedSize
        )
        if bytesRead == expectedSize, information.pbi_pid == UInt32(processID) {
            return .running(
                .darwin(
                    processID: processID,
                    startSeconds: information.pbi_start_tvsec,
                    startMicroseconds: information.pbi_start_tvusec
                )
            )
        }

        if kill(processID, 0) == -1, errno == ESRCH {
            return .notRunning
        }
        throw DaemonInfrastructureError.processIdentityUnavailable(
            processID: processID,
            reason: "proc_pidinfo_failed"
        )
#elseif canImport(Glibc)
        let statPath = "/proc/\(processID)/stat"
        do {
            let contents = try String(contentsOfFile: statPath, encoding: .utf8)
            guard let commandEnd = contents.lastIndex(of: ")") else {
                throw DaemonInfrastructureError.processIdentityUnavailable(
                    processID: processID,
                    reason: "malformed_proc_stat"
                )
            }
            let fields = contents[contents.index(after: commandEnd)...]
                .split(whereSeparator: \.isWhitespace)
            guard fields.count > 19, let startTicks = UInt64(fields[19]) else {
                throw DaemonInfrastructureError.processIdentityUnavailable(
                    processID: processID,
                    reason: "missing_proc_start_ticks"
                )
            }
            return .running(.linux(processID: processID, startTicks: startTicks))
        } catch let error as DaemonInfrastructureError {
            throw error
        } catch {
            if kill(processID, 0) == -1, errno == ESRCH {
                return .notRunning
            }
            throw DaemonInfrastructureError.processIdentityUnavailable(
                processID: processID,
                reason: "proc_stat_unreadable_\(String(describing: error))"
            )
        }
#else
        throw DaemonInfrastructureError.unsupportedPlatform(operation: "process_start_identity")
#endif
    }

    func current() throws -> DaemonProcessStartIdentity {
        let processID = Int32(ProcessInfo.processInfo.processIdentifier)
        switch try lookup(processID: processID) {
        case let .running(identity):
            return identity
        case .notRunning:
            throw DaemonInfrastructureError.processIdentityUnavailable(
                processID: processID,
                reason: "current_process_reported_not_running"
            )
        }
    }
}
