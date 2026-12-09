import SwiftUI

/// The selected gauge's details as form sections; a reading the platform doesn't report (PSS
/// and heaps exist only on Android) is left out instead of showing as unavailable.
struct PerformanceMetricsDetailView: View {
    let group: PerformanceGroup
    let details: DesktopPerformanceDetails
    let diagnosticNote: DesktopPerformanceNote?

    var body: some View {
        switch group {
        case .cpu:
            if let process = details.process { processSection(process) }
        case .memory:
            if let memory = details.memory { memorySection(memory) }
        case .disk:
            if let disk = details.diskIO { diskSection(disk) }
        case .network:
            if let network = details.network { networkSection(network) }
        case .frames:
            if let frames = details.frames { framesSection(frames) }
            if let hang = details.hang { hangSection(hang) }
        }
        if diagnosticNote != nil || !details.diagnostics.isEmpty { diagnosticsSection }
    }

    private func processSection(_ metrics: DesktopPerformanceProcessMetrics) -> some View {
        Section("performance.details.process") {
            integerRow("performance.details.process.threads", metrics.threadCount)
            integerRow("performance.details.process.running_threads", metrics.runningThreadCount)
            integerRow("performance.details.process.file_descriptors", metrics.fileDescriptorCount)
        }
    }

    private func memorySection(_ metrics: DesktopPerformanceMemoryMetrics) -> some View {
        Section("performance.details.memory") {
            byteRow("performance.details.memory.physical_footprint", metrics.physicalFootprintBytes)
            byteRow("performance.details.memory.peak_footprint", metrics.peakPhysicalFootprintBytes)
            byteRow("performance.details.memory.virtual", metrics.virtualMemoryBytes)
            byteRow("performance.details.memory.wired", metrics.wiredMemoryBytes)
            byteRow("performance.details.memory.total_pss", metrics.totalPSSBytes)
            byteRow("performance.details.memory.java_heap", metrics.javaHeapBytes)
            byteRow("performance.details.memory.native_heap", metrics.nativeHeapBytes)
            byteRow("performance.details.memory.graphics", metrics.graphicsBytes)
            byteRow("performance.details.memory.code", metrics.codeBytes)
            byteRow("performance.details.memory.stack", metrics.stackBytes)
            byteRow("performance.details.memory.system", metrics.systemBytes)
        }
    }

    private func diskSection(_ metrics: DesktopPerformanceDiskIOMetrics) -> some View {
        Section("performance.details.disk") {
            byteRow("performance.details.disk.read", metrics.readBytes)
            byteRow("performance.details.disk.written", metrics.writtenBytes)
            rateRow("performance.details.disk.read_rate", metrics.readBytesPerSecond)
            rateRow("performance.details.disk.write_rate", metrics.writtenBytesPerSecond)
        }
    }

    private func networkSection(_ metrics: DesktopPerformanceNetworkMetrics) -> some View {
        Section("performance.details.network") {
            rateRow("performance.details.network.receive_rate", metrics.receivedBytesPerSecond)
            rateRow("performance.details.network.send_rate", metrics.sentBytesPerSecond)
            integerRow("performance.details.network.open_sockets", metrics.openSocketCount)
            integerRow("performance.details.network.established_connections", metrics.establishedConnectionCount)
        }
    }

    private func framesSection(_ metrics: DesktopPerformanceFrameMetrics) -> some View {
        Section("performance.details.frames") {
            percentRow("performance.details.frames.jank", metrics.jankPercent)
            integerRow("performance.details.frames.dropped", metrics.droppedFrameCount)
            integerRow("performance.details.frames.total", metrics.totalFrameCount)
            millisecondsRow("performance.details.frames.p50", metrics.p50Milliseconds)
            millisecondsRow("performance.details.frames.p90", metrics.p90Milliseconds)
            millisecondsRow("performance.details.frames.p95", metrics.p95Milliseconds)
            millisecondsRow("performance.details.frames.p99", metrics.p99Milliseconds)
            millisecondsRow("performance.details.frames.deadline", metrics.frameDeadlineMilliseconds)
            numberRow("performance.details.frames.refresh_rate", metrics.refreshRateHz)
        }
    }

    private func hangSection(_ metrics: DesktopPerformanceHangMetrics) -> some View {
        Section("performance.details.hang") {
            LabeledContent("performance.details.hang.state") { Text(hangStateTitle(metrics.state)) }
            millisecondsRow("performance.details.hang.stall", metrics.observedStallMilliseconds)
            if let reason = metrics.reasonCode {
                LabeledContent("performance.details.hang.reason") {
                    Text(verbatim: reason).textSelection(.enabled)
                }
            }
        }
    }

    private var diagnosticsSection: some View {
        Section("performance.details.diagnostics") {
            if let diagnosticNote {
                // The Desktop's own text when it has one; the daemon's English note is the last resort.
                if let message = diagnosticNote.localizedMessage {
                    Text(message)
                        .textSelection(.enabled)
                } else {
                    Text(verbatim: diagnosticNote.message)
                        .textSelection(.enabled)
                }
            }
            ForEach(details.diagnostics) { diagnostic in
                VStack(alignment: .leading, spacing: 2) {
                    // The Desktop's own text when it has one; the daemon's English message is the last resort.
                    if let message = diagnostic.localizedMessage {
                        Text(message)
                    } else {
                        Text(verbatim: diagnostic.message)
                    }
                    Text(verbatim: diagnostic.code)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private func byteRow(_ title: LocalizedStringResource, _ value: UInt64?) -> some View {
        if let value, value <= UInt64(Int64.max) {
            LabeledContent(title) { Text(Int64(value), format: .byteCount(style: .memory)) }
        }
    }

    @ViewBuilder
    private func rateRow(_ title: LocalizedStringResource, _ value: Double?) -> some View {
        if let value, value.isFinite, value >= 0, value <= Double(Int64.max) {
            LabeledContent(title) {
                Text(Int64(value.rounded()), format: .byteCount(style: .memory))
                    + Text("performance.unit.per_second_suffix")
            }
        }
    }

    @ViewBuilder
    private func integerRow(_ title: LocalizedStringResource, _ value: Int?) -> some View {
        if let value {
            LabeledContent(title) { Text(value, format: .number) }
        }
    }

    @ViewBuilder
    private func millisecondsRow(_ title: LocalizedStringResource, _ value: Double?) -> some View {
        if let value, value.isFinite, value >= 0 {
            LabeledContent(title) {
                Text(value, format: .number.precision(.fractionLength(0...2)))
                    + Text("performance.unit.milliseconds_suffix")
            }
        }
    }

    @ViewBuilder
    private func percentRow(_ title: LocalizedStringResource, _ value: Double?) -> some View {
        if let value, value.isFinite, value >= 0 {
            LabeledContent(title) { Text(value / 100, format: .percent.precision(.fractionLength(0...1))) }
        }
    }

    @ViewBuilder
    private func numberRow(_ title: LocalizedStringResource, _ value: Double?) -> some View {
        if let value, value.isFinite, value >= 0 {
            LabeledContent(title) { Text(value, format: .number.precision(.fractionLength(0...2))) }
        }
    }

    private func hangStateTitle(_ state: DesktopPerformanceHangState) -> LocalizedStringResource {
        switch state {
        case .responsive: "performance.details.hang.responsive"
        case .stale: "performance.details.hang.stale"
        case .hung: "performance.details.hang.hung"
        }
    }
}
