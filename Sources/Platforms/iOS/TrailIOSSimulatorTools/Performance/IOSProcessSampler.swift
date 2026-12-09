import Darwin
import Dispatch
import Foundation

struct IOSProcessMeasurement: Hashable, Sendable {
    let cpuPercent: Double
    let residentMemoryBytes: UInt64
    let physicalFootprintBytes: UInt64?
    let peakPhysicalFootprintBytes: UInt64?
    let virtualMemoryBytes: UInt64?
    let wiredMemoryBytes: UInt64?
    let threadCount: Int?
    let runningThreadCount: Int?
    let fileDescriptorCount: Int?
    let diskReadBytes: UInt64?
    let diskWrittenBytes: UInt64?
    let diskReadBytesPerSecond: Double?
    let diskWrittenBytesPerSecond: Double?
    let openSocketCount: Int?
    let establishedConnectionCount: Int?

    init(
        cpuPercent: Double,
        residentMemoryBytes: UInt64,
        physicalFootprintBytes: UInt64? = nil,
        peakPhysicalFootprintBytes: UInt64? = nil,
        virtualMemoryBytes: UInt64? = nil,
        wiredMemoryBytes: UInt64? = nil,
        threadCount: Int? = nil,
        runningThreadCount: Int? = nil,
        fileDescriptorCount: Int? = nil,
        diskReadBytes: UInt64? = nil,
        diskWrittenBytes: UInt64? = nil,
        diskReadBytesPerSecond: Double? = nil,
        diskWrittenBytesPerSecond: Double? = nil,
        openSocketCount: Int? = nil,
        establishedConnectionCount: Int? = nil
    ) {
        self.cpuPercent = cpuPercent
        self.residentMemoryBytes = residentMemoryBytes
        self.physicalFootprintBytes = physicalFootprintBytes
        self.peakPhysicalFootprintBytes = peakPhysicalFootprintBytes
        self.virtualMemoryBytes = virtualMemoryBytes
        self.wiredMemoryBytes = wiredMemoryBytes
        self.threadCount = threadCount
        self.runningThreadCount = runningThreadCount
        self.fileDescriptorCount = fileDescriptorCount
        self.diskReadBytes = diskReadBytes
        self.diskWrittenBytes = diskWrittenBytes
        self.diskReadBytesPerSecond = diskReadBytesPerSecond
        self.diskWrittenBytesPerSecond = diskWrittenBytesPerSecond
        self.openSocketCount = openSocketCount
        self.establishedConnectionCount = establishedConnectionCount
    }
}

protocol IOSProcessSampling: Sendable {
    func sample(processID: Int) async throws -> IOSProcessMeasurement?
}

struct LibprocIOSProcessSampler: IOSProcessSampling {
    private struct ResourceUsage {
        let physicalFootprintBytes: UInt64?
        let peakPhysicalFootprintBytes: UInt64?
        let wiredMemoryBytes: UInt64
        let diskReadBytes: UInt64
        let diskWrittenBytes: UInt64
    }

    private struct FileDescriptors {
        let count: Int
        let openSocketCount: Int?
        let establishedConnectionCount: Int?
    }

    private struct Snapshot {
        let cpuNanoseconds: UInt64
        let residentMemoryBytes: UInt64
        let virtualMemoryBytes: UInt64
        let threadCount: Int?
        let runningThreadCount: Int?
        let resourceUsage: ResourceUsage?
        let fileDescriptors: FileDescriptors?
    }

    func sample(processID: Int) async throws -> IOSProcessMeasurement? {
        guard let first = snapshot(processID: processID) else { return nil }
        let started = DispatchTime.now().uptimeNanoseconds
        try await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled,
              let second = snapshot(processID: processID)
        else { return nil }
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        guard elapsed > 0, second.cpuNanoseconds >= first.cpuNanoseconds else { return nil }
        let cpuDelta = second.cpuNanoseconds - first.cpuNanoseconds
        let readRate = Self.byteRate(
            from: first.resourceUsage?.diskReadBytes,
            to: second.resourceUsage?.diskReadBytes,
            elapsedNanoseconds: elapsed
        )
        let writeRate = Self.byteRate(
            from: first.resourceUsage?.diskWrittenBytes,
            to: second.resourceUsage?.diskWrittenBytes,
            elapsedNanoseconds: elapsed
        )
        return IOSProcessMeasurement(
            cpuPercent: (Double(cpuDelta) / Double(elapsed)) * 100,
            residentMemoryBytes: second.residentMemoryBytes,
            physicalFootprintBytes: second.resourceUsage?.physicalFootprintBytes,
            peakPhysicalFootprintBytes: second.resourceUsage?.peakPhysicalFootprintBytes,
            virtualMemoryBytes: second.virtualMemoryBytes,
            wiredMemoryBytes: second.resourceUsage?.wiredMemoryBytes,
            threadCount: second.threadCount,
            runningThreadCount: second.runningThreadCount,
            fileDescriptorCount: second.fileDescriptors?.count,
            diskReadBytes: second.resourceUsage?.diskReadBytes,
            diskWrittenBytes: second.resourceUsage?.diskWrittenBytes,
            diskReadBytesPerSecond: readRate,
            diskWrittenBytesPerSecond: writeRate,
            openSocketCount: second.fileDescriptors?.openSocketCount,
            establishedConnectionCount: second.fileDescriptors?.establishedConnectionCount
        )
    }

    private func snapshot(processID: Int) -> Snapshot? {
        guard let pid = Int32(exactly: processID), pid > 0 else { return nil }
        var info = proc_taskinfo()
        let expected = Int32(MemoryLayout<proc_taskinfo>.stride)
        let received = withUnsafeMutablePointer(to: &info) { pointer in
            proc_pidinfo(pid, PROC_PIDTASKINFO, 0, pointer, expected)
        }
        guard received == expected else { return nil }
        let (cpu, overflow) = info.pti_total_user.addingReportingOverflow(info.pti_total_system)
        guard !overflow, info.pti_resident_size > 0 else { return nil }
        return Snapshot(
            cpuNanoseconds: cpu,
            residentMemoryBytes: info.pti_resident_size,
            virtualMemoryBytes: info.pti_virtual_size,
            threadCount: Self.positiveInt(info.pti_threadnum),
            runningThreadCount: Self.nonnegativeInt(info.pti_numrunning),
            resourceUsage: resourceUsage(processID: pid),
            fileDescriptors: fileDescriptors(processID: pid)
        )
    }

    private func resourceUsage(processID: Int32) -> ResourceUsage? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(processID, RUSAGE_INFO_V4, rebound)
            }
        }
        guard result == 0 else { return nil }
        return ResourceUsage(
            physicalFootprintBytes: Self.positiveUInt64(info.ri_phys_footprint),
            peakPhysicalFootprintBytes: Self.positiveUInt64(info.ri_lifetime_max_phys_footprint),
            wiredMemoryBytes: info.ri_wired_size,
            diskReadBytes: info.ri_diskio_bytesread,
            diskWrittenBytes: info.ri_diskio_byteswritten
        )
    }

    private func fileDescriptors(processID: Int32) -> FileDescriptors? {
        let requiredBytes = proc_pidinfo(processID, PROC_PIDLISTFDS, 0, nil, 0)
        guard requiredBytes > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var entries = [proc_fdinfo](
            repeating: proc_fdinfo(),
            count: max(1, Int(requiredBytes) / stride + 16)
        )
        let receivedBytes = entries.withUnsafeMutableBytes { buffer in
            proc_pidinfo(
                processID,
                PROC_PIDLISTFDS,
                0,
                buffer.baseAddress,
                Int32(buffer.count)
            )
        }
        guard receivedBytes > 0 else { return nil }
        let count = Int(receivedBytes) / stride
        var openSocketCount = 0
        var establishedConnectionCount = 0
        var socketInformationComplete = true
        for entry in entries.prefix(count) where entry.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let socketBytes = withUnsafeMutablePointer(to: &socket) { pointer in
                proc_pidfdinfo(
                    processID,
                    entry.proc_fd,
                    PROC_PIDFDSOCKETINFO,
                    pointer,
                    Int32(MemoryLayout<socket_fdinfo>.stride)
                )
            }
            guard socketBytes == Int32(MemoryLayout<socket_fdinfo>.stride) else {
                socketInformationComplete = false
                continue
            }
            let family = socket.psi.soi_family
            guard family == AF_INET || family == AF_INET6 else { continue }
            openSocketCount += 1
            if Int32(socket.psi.soi_state) & SOI_S_ISCONNECTED != 0 {
                establishedConnectionCount += 1
            }
        }
        return FileDescriptors(
            count: count,
            openSocketCount: socketInformationComplete ? openSocketCount : nil,
            establishedConnectionCount: socketInformationComplete
                ? establishedConnectionCount
                : nil
        )
    }

    static func byteRate(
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

    private static func positiveInt(_ value: Int32) -> Int? {
        value > 0 ? Int(value) : nil
    }

    private static func nonnegativeInt(_ value: Int32) -> Int? {
        value >= 0 ? Int(value) : nil
    }

    private static func positiveUInt64(_ value: UInt64) -> UInt64? {
        value > 0 ? value : nil
    }
}
