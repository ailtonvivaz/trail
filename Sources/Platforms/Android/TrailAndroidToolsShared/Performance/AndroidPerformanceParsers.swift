import Foundation

struct AndroidCPUJiffySnapshot: Hashable, Sendable {
    let process: UInt64
    let system: UInt64
}

struct AndroidProcessPerformanceSnapshot: Hashable, Sendable {
    let cpu: AndroidCPUJiffySnapshot
    let threadCount: Int?
    let fileDescriptorCount: Int?
    let diskReadBytes: UInt64?
    let diskWrittenBytes: UInt64?
}

struct AndroidMemoryMeasurement: Hashable, Sendable {
    let totalPSSBytes: UInt64?
    let javaHeapBytes: UInt64?
    let nativeHeapBytes: UInt64?
    let graphicsBytes: UInt64?
    let codeBytes: UInt64?
    let stackBytes: UInt64?
    let systemBytes: UInt64?

    var isEmpty: Bool {
        [
            totalPSSBytes,
            javaHeapBytes,
            nativeHeapBytes,
            graphicsBytes,
            codeBytes,
            stackBytes,
            systemBytes,
        ].allSatisfy { $0 == nil }
    }
}

struct AndroidFrameMeasurement: Hashable, Sendable {
    let jankPercent: Double?
    let droppedFrameCount: Int?
    let totalFrameCount: Int
    let p50Milliseconds: Double?
    let p90Milliseconds: Double?
    let p95Milliseconds: Double?
    let p99Milliseconds: Double?
}

enum AndroidPerformanceParsers {
    static func processJiffies(_ output: String) -> UInt64? {
        guard let close = output.lastIndex(of: ")") else { return nil }
        let fields = output[output.index(after: close)...]
            .split(whereSeparator: \Character.isWhitespace)
        // After comm: index 0 is state (field 3). utime/field14 and stime/field15
        // therefore live at indexes 11 and 12.
        guard fields.count > 12,
              let user = UInt64(fields[11]),
              let system = UInt64(fields[12])
        else { return nil }
        let (total, overflow) = user.addingReportingOverflow(system)
        return overflow ? nil : total
    }

    static func systemJiffies(_ output: String) -> UInt64? {
        guard let line = output.split(whereSeparator: \Character.isNewline).first(where: {
            $0.hasPrefix("cpu ")
        }) else { return nil }
        let values = line.split(whereSeparator: \Character.isWhitespace).dropFirst()
        guard !values.isEmpty else { return nil }
        var total: UInt64 = 0
        for value in values {
            guard let parsed = UInt64(value) else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(parsed)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }

    static func snapshot(_ output: String) -> AndroidCPUJiffySnapshot? {
        let parts = output.components(separatedBy: "@@@")
        guard parts.count >= 2,
              let process = processJiffies(parts[0]),
              let system = systemJiffies(parts[1])
        else { return nil }
        return AndroidCPUJiffySnapshot(process: process, system: system)
    }

    static func processSnapshot(_ output: String) -> AndroidProcessPerformanceSnapshot? {
        let parts = output.components(separatedBy: "@@@")
        guard parts.count >= 5,
              let cpu = snapshot(parts[0] + "@@@" + parts[1])
        else { return nil }
        let threadCount = firstInteger(matching: "Threads:", in: parts[2]).flatMap(positiveInt)
        let fileDescriptorCount = leadingUnsignedInteger(in: parts[3]).flatMap(nonnegativeInt)
        return AndroidProcessPerformanceSnapshot(
            cpu: cpu,
            threadCount: threadCount,
            fileDescriptorCount: fileDescriptorCount,
            diskReadBytes: firstInteger(matching: "read_bytes:", in: parts[4]),
            diskWrittenBytes: firstInteger(matching: "write_bytes:", in: parts[4])
        )
    }

    static func cpuPercent(
        from first: AndroidCPUJiffySnapshot,
        to second: AndroidCPUJiffySnapshot,
    ) -> Double? {
        guard second.system > first.system,
              second.process >= first.process
        else { return nil }
        let systemDelta = second.system - first.system
        let processDelta = second.process - first.process
        let value = (100 * Double(processDelta)) / Double(systemDelta)
        guard value.isFinite, value >= 0 else { return nil }
        return (value * 10).rounded() / 10
    }

    static func totalPSSBytes(_ output: String) -> UInt64? {
        memory(output).totalPSSBytes
    }

    static func memory(_ output: String) -> AndroidMemoryMeasurement {
        var totalPSSKilobytes: UInt64?
        var fallbackKilobytes: UInt64?
        var javaHeapKilobytes: UInt64?
        var nativeHeapKilobytes: UInt64?
        var graphicsKilobytes: UInt64?
        var codeKilobytes: UInt64?
        var stackKilobytes: UInt64?
        var systemKilobytes: UInt64?
        for rawLine in output.split(whereSeparator: \Character.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("TOTAL PSS:") {
                totalPSSKilobytes = leadingUnsignedInteger(
                    in: line.dropFirst("TOTAL PSS:".count)
                )
                continue
            }
            if line.hasPrefix("TOTAL "), fallbackKilobytes == nil {
                fallbackKilobytes = leadingUnsignedInteger(
                    in: line.dropFirst("TOTAL ".count)
                )
            }
            javaHeapKilobytes = javaHeapKilobytes ?? summaryKilobytes("Java Heap:", line: line)
            nativeHeapKilobytes = nativeHeapKilobytes ?? summaryKilobytes("Native Heap:", line: line)
            graphicsKilobytes = graphicsKilobytes ?? summaryKilobytes("Graphics:", line: line)
            codeKilobytes = codeKilobytes ?? summaryKilobytes("Code:", line: line)
            stackKilobytes = stackKilobytes ?? summaryKilobytes("Stack:", line: line)
            systemKilobytes = systemKilobytes ?? summaryKilobytes("System:", line: line)
        }
        return AndroidMemoryMeasurement(
            totalPSSBytes: (totalPSSKilobytes ?? fallbackKilobytes).flatMap {
                bytes(fromKilobytes: $0, requiresPositive: true)
            },
            javaHeapBytes: javaHeapKilobytes.flatMap { bytes(fromKilobytes: $0) },
            nativeHeapBytes: nativeHeapKilobytes.flatMap { bytes(fromKilobytes: $0) },
            graphicsBytes: graphicsKilobytes.flatMap { bytes(fromKilobytes: $0) },
            codeBytes: codeKilobytes.flatMap { bytes(fromKilobytes: $0) },
            stackBytes: stackKilobytes.flatMap { bytes(fromKilobytes: $0) },
            systemBytes: systemKilobytes.flatMap { bytes(fromKilobytes: $0) }
        )
    }

    static func frames(_ output: String) -> AndroidFrameMeasurement? {
        guard let totalRaw = firstInteger(matching: "Total frames rendered:", in: output),
              let totalFrameCount = positiveInt(totalRaw)
        else { return nil }
        let droppedFrameCount = firstInteger(matching: "Janky frames:", in: output)
            .flatMap(nonnegativeInt)
        let jankPercent = firstDecimal(inParenthesesAfter: "Janky frames:", in: output)
        guard droppedFrameCount.map({ $0 <= totalFrameCount }) ?? true,
              jankPercent.map({ $0.isFinite && (0 ... 100).contains($0) }) ?? true
        else { return nil }
        return AndroidFrameMeasurement(
            jankPercent: jankPercent.map(roundToSingleDecimal),
            droppedFrameCount: droppedFrameCount,
            totalFrameCount: totalFrameCount,
            p50Milliseconds: percentile(50, in: output),
            p90Milliseconds: percentile(90, in: output),
            p95Milliseconds: percentile(95, in: output),
            p99Milliseconds: percentile(99, in: output)
        )
    }

    static func bytesPerSecond(
        from first: UInt64?,
        to second: UInt64?,
        elapsedNanoseconds: UInt64
    ) -> Double? {
        guard let first,
              let second,
              second >= first,
              elapsedNanoseconds > 0
        else { return nil }
        return (Double(second - first) * 1_000_000_000) / Double(elapsedNanoseconds)
    }

    private static func leadingUnsignedInteger(in value: some StringProtocol) -> UInt64? {
        guard let token = value.split(whereSeparator: { $0.isWhitespace }).first else { return nil }
        let digits = token.prefix(while: \.isNumber)
        guard !digits.isEmpty
        else { return nil }
        return UInt64(String(digits))
    }

    private static func bytes(
        fromKilobytes kilobytes: UInt64,
        requiresPositive: Bool = false
    ) -> UInt64? {
        guard !requiresPositive || kilobytes > 0 else { return nil }
        let (bytes, overflow) = kilobytes.multipliedReportingOverflow(by: 1024)
        return overflow ? nil : bytes
    }

    private static func summaryKilobytes(_ label: String, line: String) -> UInt64? {
        guard line.hasPrefix(label) else { return nil }
        return leadingUnsignedInteger(in: line.dropFirst(label.count))
    }

    private static func firstInteger(matching label: String, in output: String) -> UInt64? {
        for rawLine in output.split(whereSeparator: \Character.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let range = line.range(of: label) else { continue }
            if let value = leadingUnsignedInteger(in: line[range.upperBound...]) {
                return value
            }
        }
        return nil
    }

    private static func firstDecimal(inParenthesesAfter label: String, in output: String) -> Double? {
        for rawLine in output.split(whereSeparator: \Character.isNewline) {
            let line = String(rawLine)
            guard line.contains(label),
                  let open = line.lastIndex(of: "("),
                  let percent = line[open...].firstIndex(of: "%")
            else { continue }
            let value = line[line.index(after: open) ..< percent]
            return Double(value.trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func percentile(_ percentile: Int, in output: String) -> Double? {
        guard let value = firstInteger(matching: "\(percentile)th percentile:", in: output),
              value > 0
        else { return nil }
        return Double(value)
    }

    private static func positiveInt(_ value: UInt64) -> Int? {
        guard value > 0 else { return nil }
        return Int(exactly: value)
    }

    private static func nonnegativeInt(_ value: UInt64) -> Int? {
        Int(exactly: value)
    }

    private static func roundToSingleDecimal(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }
}
