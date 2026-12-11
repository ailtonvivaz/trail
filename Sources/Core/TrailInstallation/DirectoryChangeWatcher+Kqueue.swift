#if canImport(Darwin)
    import Darwin
    import Dispatch

    // kqueue vnode events on the folder descriptor.
    extension DirectoryChangeWatcher {
        static func makeSource(
            path: String, events: Events, queue: DispatchQueue, handler: @escaping @Sendable (Events) -> Void
        ) throws(Failure) -> any DispatchSourceProtocol {
            let descriptor = open(path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure(path: path, errno: errno) }
            var mask: DispatchSource.FileSystemEvent = []
            if events.contains(.entries) { mask.insert(.write) }
            if events.contains(.removed) { mask.insert(.delete) }
            if events.contains(.renamed) { mask.insert(.rename) }
            if events.contains(.attributes) { mask.formUnion([.link, .attrib]) }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: mask, queue: queue)
            source.setEventHandler { [unowned source] in
                let data = source.data
                var happened: Events = []
                if data.contains(.write) { happened.insert(.entries) }
                if data.contains(.delete) { happened.insert(.removed) }
                if data.contains(.rename) { happened.insert(.renamed) }
                if !data.isDisjoint(with: [.link, .attrib]) { happened.insert(.attributes) }
                happened.formIntersection(events)
                if !happened.isEmpty { handler(happened) }
            }
            source.setCancelHandler { close(descriptor) }
            return source
        }
    }
#endif
