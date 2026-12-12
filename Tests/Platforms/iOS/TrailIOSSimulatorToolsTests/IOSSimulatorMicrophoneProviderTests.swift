import Darwin
import Foundation
import Testing
@testable import TrailIOSSimulatorTools

@Suite("Simulator microphone reader", .timeLimit(.minutes(1)))
struct IOSSimulatorMicrophoneProviderTests {
    @Test("An input FIFO without a reader cannot start the Mac microphone")
    func noReader() throws {
        try withPipe { directory in
            #expect(SimulatorMicrophoneReader.state(in: directory, processAlive: true) == .paused)
        }
    }

    @Test("An exited app can report a final duration but cannot start capture")
    func processExited() throws {
        try withPipe { directory in
            let reader = try openReader(directory)
            defer { Darwin.close(reader) }
            #expect(SimulatorMicrophoneReader.state(in: directory, processAlive: false) == .failed)
            try Data("0.125".utf8).write(to: directory.appendingPathComponent("finished"))
            #expect(SimulatorMicrophoneReader.state(in: directory, processAlive: false) == .finished(0.125))
        }
    }

    @Test("A paused reader cannot restart capture until the pause marker disappears")
    func pauseMarker() throws {
        try withPipe { directory in
            let reader = try openReader(directory)
            defer { Darwin.close(reader) }
            let paused = directory.appendingPathComponent("paused")
            try Data().write(to: paused)
            #expect(SimulatorMicrophoneReader.state(in: directory, processAlive: true) == .paused)
            try FileManager.default.removeItem(at: paused)
            #expect(SimulatorMicrophoneReader.state(in: directory, processAlive: true) == .ready)
        }
    }

    @Test("Only the new capture can write after a rapid pause and resume")
    func resume() throws {
        try withPipe { directory in
            let previous = SimulatorMicrophoneWriter(directory: directory)
            let first = try openReader(directory)
            Darwin.close(first)
            #expect(previous.send(Data([1, 2])) == .readerLost)
            let reader = try openReader(directory)
            defer { Darwin.close(reader) }
            #expect(SimulatorMicrophoneReader.state(in: directory, processAlive: true) == .ready)
            let current = SimulatorMicrophoneWriter(directory: directory)
            #expect(!previous.close())
            #expect(previous.send(Data([3, 4])) == .inactive)
            #expect(current.send(Data([5, 6])) == .sent)
            var bytes = [UInt8](repeating: 0, count: 4)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(reader, $0.baseAddress, $0.count) }
            #expect(count == 2)
            #expect(bytes == [5, 6, 0, 0])
        }
    }

    @Test("Late failure and PCM callbacks are ignored after shutdown")
    func shutdown() throws {
        try withPipe { directory in
            let reader = try openReader(directory)
            defer { Darwin.close(reader) }
            let writer = SimulatorMicrophoneWriter(directory: directory)
            #expect(writer.close())
            #expect(!writer.close())
            #expect(writer.send(Data([3, 4])) == .inactive)
            var byte: UInt8 = 0
            let count = Darwin.read(reader, &byte, 1)
            let empty = count == 0 || (count == -1 && errno == EAGAIN)
            #expect(empty)
        }
    }

    @Test("A regular file cannot stand in for the input FIFO")
    func wrongFileType() throws {
        try withPipe { directory in
            let input = directory.appendingPathComponent("input")
            try FileManager.default.removeItem(at: input)
            try Data([9]).write(to: input)
            #expect(SimulatorMicrophoneReader.state(in: directory, processAlive: true) == .paused)
            #expect(SimulatorMicrophoneWriter(directory: directory).send(Data([3, 4])) == .readerLost)
            #expect(try Data(contentsOf: input) == Data([9]))
        }
    }

    private func withPipe(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try #require(mkfifo(directory.appendingPathComponent("input").path, 0o600) == 0)
        try body(directory)
    }

    private func openReader(_ directory: URL) throws -> Int32 {
        let fd = open(directory.appendingPathComponent("input").path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        try #require(fd >= 0)
        return fd
    }
}
