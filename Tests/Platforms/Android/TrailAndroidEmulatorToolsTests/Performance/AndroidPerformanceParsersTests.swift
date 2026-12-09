import Testing
@testable import TrailAndroidToolsShared

@Suite("Android /proc and meminfo parsers")
struct AndroidPerformanceParsersTests {
    @Test("Process stat uses the last closing parenthesis and sums utime plus stime")
    func parsesProcessStatWithComplexComm() {
        let output = "1234 (my (weird) app) S 1 1 1 0 -1 0 0 0 0 0 30 20"
        #expect(AndroidPerformanceParsers.processJiffies(output) == 50)
        #expect(AndroidPerformanceParsers.processJiffies("garbage, no parens") == nil)
    }

    @Test("System stat sums only the aggregate cpu row")
    func parsesSystemStat() {
        let output = """
        cpu  100 200 300 400 0 0 0 0 0 0
        cpu0 10 20 30 40 0 0 0 0 0 0
        """
        #expect(AndroidPerformanceParsers.systemJiffies(output) == 1000)
        #expect(AndroidPerformanceParsers.systemJiffies("cpu0 1 2 3") == nil)
    }

    @Test("CPU percentage is a one-decimal delta and rejects stale counters")
    func computesCPUPercent() {
        let first = AndroidCPUJiffySnapshot(process: 150, system: 1000)
        #expect(AndroidPerformanceParsers.cpuPercent(
            from: first,
            to: AndroidCPUJiffySnapshot(process: 200, system: 1100),
        ) == 50)
        #expect(AndroidPerformanceParsers.cpuPercent(
            from: first,
            to: AndroidCPUJiffySnapshot(process: 140, system: 1100),
        ) == nil)
        #expect(AndroidPerformanceParsers.cpuPercent(
            from: first,
            to: AndroidCPUJiffySnapshot(process: 160, system: 1000),
        ) == nil)
    }

    @Test("App Summary TOTAL PSS wins and converts KiB to bytes")
    func parsesTotalPSS() {
        let output = """
        ** MEMINFO in pid 555 [com.acme.app] **
          TOTAL                       999     888
          TOTAL PSS:      12345
          Java Heap:       1000
        """
        #expect(AndroidPerformanceParsers.totalPSSBytes(output) == 12_641_280)
    }

    @Test("Legacy TOTAL row is a fallback and zero remains absent")
    func parsesLegacyTotalFallback() {
        #expect(AndroidPerformanceParsers.totalPSSBytes("  TOTAL 100 2 3\n") == 102_400)
        #expect(AndroidPerformanceParsers.totalPSSBytes(
            "  TOTAL SWAP PSS: 777\n  TOTAL 100 2 3\n",
        ) == 102_400)
        #expect(AndroidPerformanceParsers.totalPSSBytes("  TOTAL SWAP PSS: 777\n") == nil)
        #expect(AndroidPerformanceParsers.totalPSSBytes("  TOTAL PSS: 0\n") == nil)
        #expect(AndroidPerformanceParsers.totalPSSBytes("  TOTAL PSS: -1\n") == nil)
        #expect(AndroidPerformanceParsers.totalPSSBytes("No process found\n") == nil)
    }

    @Test("Process detail keeps only native observations and computes bounded I/O rates")
    func parsesProcessDetail() throws {
        let output = """
        555 (app) S 1 1 1 0 -1 0 0 0 0 0 150 0
        @@@
        cpu  1000 0 0 0 0 0 0 0 0 0
        @@@
        Name:\tapp
        Threads:\t18
        @@@
        73
        @@@
        rchar: 1
        read_bytes: 4096
        write_bytes: 8192
        """
        let snapshot = try #require(AndroidPerformanceParsers.processSnapshot(output))

        #expect(snapshot.cpu.process == 150)
        #expect(snapshot.threadCount == 18)
        #expect(snapshot.fileDescriptorCount == 73)
        #expect(snapshot.diskReadBytes == 4_096)
        #expect(snapshot.diskWrittenBytes == 8_192)
        #expect(AndroidPerformanceParsers.bytesPerSecond(
            from: 4_096,
            to: 6_144,
            elapsedNanoseconds: 500_000_000
        ) == 4_096)
        #expect(AndroidPerformanceParsers.bytesPerSecond(
            from: 8_192,
            to: 4_096,
            elapsedNanoseconds: 500_000_000
        ) == nil)

        let zeroDescriptors = AndroidPerformanceParsers.processSnapshot(
            output.replacingOccurrences(of: "\n73\n", with: "\n0\n")
        )
        #expect(zeroDescriptors?.fileDescriptorCount == 0)
    }

    @Test("App Summary memory breakdown preserves observed zero categories")
    func parsesMemoryBreakdown() {
        let measurement = AndroidPerformanceParsers.memory("""
        App Summary
        Java Heap:      1000
        Native Heap:    2000
        Code:            300
        Stack:             0
        Graphics:        400
        System:          500
        TOTAL PSS:      4200
        """)

        #expect(measurement.totalPSSBytes == 4_300_800)
        #expect(measurement.javaHeapBytes == 1_024_000)
        #expect(measurement.nativeHeapBytes == 2_048_000)
        #expect(measurement.graphicsBytes == 409_600)
        #expect(measurement.codeBytes == 307_200)
        #expect(measurement.stackBytes == 0)
        #expect(measurement.systemBytes == 512_000)
    }

    @Test("gfxinfo exposes only a non-empty, internally consistent frame window")
    func parsesFrameDetail() throws {
        let frame = try #require(AndroidPerformanceParsers.frames("""
        Total frames rendered: 120
        Janky frames: 12 (10.00%)
        50th percentile: 8ms
        90th percentile: 12ms
        95th percentile: 16ms
        99th percentile: 24ms
        """))

        #expect(frame.totalFrameCount == 120)
        #expect(frame.droppedFrameCount == 12)
        #expect(frame.jankPercent == 10)
        #expect(frame.p50Milliseconds == 8)
        #expect(frame.p99Milliseconds == 24)
        #expect(AndroidPerformanceParsers.frames("Total frames rendered: 0\n") == nil)
        #expect(AndroidPerformanceParsers.frames("""
        Total frames rendered: 5
        Janky frames: 6 (120.0%)
        """) == nil)
    }
}
