import Darwin
import Foundation
import Synchronization
@testable import TrailIOSDevice
import TrailRuntime

struct FakeMuxDevice: Sendable, Equatable {
    let muxID: Int
    let udid: String
    let connectionType: String

    static func usb(_ muxID: Int, _ udid: String) -> Self { .init(muxID: muxID, udid: udid, connectionType: "USB") }
    static func network(_ muxID: Int, _ udid: String) -> Self {
        .init(muxID: muxID, udid: udid, connectionType: "Network")
    }

    var attachedMessage: [String: Any] {
        [
            "MessageType": "Attached",
            "DeviceID": muxID,
            "Properties": [
                "DeviceID": muxID,
                "SerialNumber": udid,
                "ConnectionType": connectionType,
                "ProductID": 4776,
            ] as [String: Any],
        ]
    }
}

/// A usbmuxd stand-in on a unix socket in a temp directory: answers `ListDevices`, and for `Listen`
/// replies `Result`, replays what is attached and then pushes `attach`/`detach` as they happen.
final class FakeUSBMuxdServer: Sendable {
    private struct State {
        var devices: [FakeMuxDevice]
        var listeners: [Int32] = []
        var connections: [Int32] = []
        var stopped = false
    }

    let directory: URL
    let path: String
    private let listener: Int32
    private let state: Mutex<State>

    init(devices: [FakeMuxDevice] = []) throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tm-\(UInt32.random(in: 0 ... UInt32.max))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("mux").path
        self.directory = directory
        self.path = path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        precondition(bound == 0 && Darwin.listen(descriptor, 8) == 0, "fake usbmuxd could not listen")
        listener = descriptor
        state = Mutex(State(devices: devices))
        let accepting = Thread { [self] in acceptLoop() }
        accepting.start()
    }

    func attach(_ device: FakeMuxDevice) {
        let targets = state.withLock { state -> [Int32] in
            state.devices.append(device)
            return state.listeners
        }
        for fd in targets { send(device.attachedMessage, to: fd) }
    }

    func detach(muxID: Int) {
        let targets = state.withLock { state -> [Int32] in
            state.devices.removeAll { $0.muxID == muxID }
            return state.listeners
        }
        for fd in targets {
            send(["MessageType": "Detached", "DeviceID": muxID], to: fd)
        }
    }

    /// How many clients are in `Listen` now (an event sent before a client listens reaches nobody).
    var listenerCount: Int { state.withLock { $0.listeners.count } }

    /// usbmuxd saved a pairing record for the device (the user tapped Trust).
    func pair(muxID: Int) {
        for fd in state.withLock({ $0.listeners }) {
            send(["MessageType": "Paired", "DeviceID": muxID], to: fd)
        }
    }

    /// Drops every client, as a usbmuxd restart would.
    func dropClients() {
        let fds = state.withLock { state -> [Int32] in
            defer { state.listeners = []; state.connections = [] }
            return state.connections
        }
        for fd in fds {
            shutdown(fd, SHUT_RDWR)
        }
    }

    func stop() {
        let fds = state.withLock { state -> [Int32] in
            state.stopped = true
            return state.connections
        }
        for fd in fds { shutdown(fd, SHUT_RDWR) }
        shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        try? FileManager.default.removeItem(at: directory)
    }

    private func acceptLoop() {
        while true {
            let connection = accept(listener, nil, nil)
            if connection < 0 { return }
            var noSigPipe: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            state.withLock { $0.connections.append(connection) }
            Thread { [self] in serve(connection) }.start()
        }
    }

    private func serve(_ fd: Int32) {
        defer {
            state.withLock { state in
                state.listeners.removeAll { $0 == fd }
                state.connections.removeAll { $0 == fd }
            }
            Darwin.close(fd)
        }
        while let request = readRequest(fd) {
            switch request["MessageType"] as? String {
            case "ListDevices":
                let list = state.withLock(\.devices).map(\.attachedMessage)
                send(["DeviceList": list], to: fd)
            case "Listen":
                send(["MessageType": "Result", "Number": 0], to: fd)
                let current = state.withLock { state -> [FakeMuxDevice] in
                    state.listeners.append(fd)
                    return state.devices
                }
                for device in current { send(device.attachedMessage, to: fd) }
            default:
                send(["MessageType": "Result", "Number": 1], to: fd)
            }
        }
    }

    private func readRequest(_ fd: Int32) -> [String: Any]? {
        guard let header = readExactly(fd, USBMuxdWire.headerLength),
              let parsed = try? USBMuxdWire.decodeHeader(header),
              let body = readExactly(fd, parsed.bodyLength)
        else { return nil }
        return try? USBMuxdWire.decodeBody(body)
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let read = data.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress! + offset, count - offset, 0) }
            if read <= 0 { return nil }
            offset += read
        }
        return data
    }

    private func send(_ message: [String: Any], to fd: Int32) {
        guard let data = try? USBMuxdWire.encode(message, tag: 1) else { return }
        data.withUnsafeBytes { _ = Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
    }
}
