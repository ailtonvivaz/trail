#if canImport(Glibc)
    import Dispatch
    import Glibc

    // inotify on the folder; the descriptor is read when the kernel queues events.
    extension DirectoryChangeWatcher {
        static func makeSource(
            path: String, events: Events, queue: DispatchQueue, handler: @escaping @Sendable (Events) -> Void
        ) throws(Failure) -> any DispatchSourceProtocol {
            let descriptor = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
            guard descriptor >= 0 else { throw Failure(path: path, errno: errno) }
            var mask: UInt32 = 0
            if events.contains(.entries) {
                mask |= UInt32(IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_CLOSE_WRITE)
            }
            if events.contains(.removed) { mask |= UInt32(IN_DELETE_SELF) }
            if events.contains(.renamed) { mask |= UInt32(IN_MOVE_SELF) }
            if events.contains(.attributes) {
                // kqueue reports a subfolder created or removed as a link count change of the folder;
                // inotify reports it as an entry with IN_ISDIR, so those entries count as attributes.
                mask |= UInt32(IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO)
            }
            guard inotify_add_watch(descriptor, path, mask | UInt32(IN_ONLYDIR)) >= 0 else {
                let code = errno
                close(descriptor)
                throw Failure(path: path, errno: code)
            }
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler {
                var happened: Events = []
                // inotify(7): a buffer of at least one event of maximum name length reads whole events.
                let capacity = 64 * (MemoryLayout<inotify_event>.size + Int(NAME_MAX) + 1)
                withUnsafeTemporaryAllocation(byteCount: capacity, alignment: MemoryLayout<inotify_event>.alignment) {
                    buffer in
                    while true {
                        let count = read(descriptor, buffer.baseAddress, capacity)
                        guard count > 0 else { break }
                        var offset = 0
                        while offset + MemoryLayout<inotify_event>.size <= count {
                            let event = buffer.baseAddress!.advanced(by: offset)
                                .loadUnaligned(as: inotify_event.self)
                            let bits = Int32(bitPattern: event.mask)
                            if bits & Int32(IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_CLOSE_WRITE) != 0 {
                                happened.insert(.entries)
                            }
                            if bits & Int32(IN_DELETE_SELF) != 0 { happened.insert(.removed) }
                            if bits & Int32(IN_MOVE_SELF) != 0 { happened.insert(.renamed) }
                            if bits & Int32(IN_ATTRIB) != 0 { happened.insert(.attributes) }
                            if bits & Int32(IN_ISDIR) != 0,
                               bits & Int32(IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO) != 0
                            {
                                happened.insert(.attributes)
                            }
                            // The kernel dropped the watch (folder gone or unmounted).
                            if bits & Int32(IN_IGNORED) != 0 { happened.insert(.removed) }
                            offset += MemoryLayout<inotify_event>.size + Int(event.len)
                        }
                    }
                }
                happened.formIntersection(events)
                if !happened.isEmpty { handler(happened) }
            }
            source.setCancelHandler { close(descriptor) }
            return source
        }
    }
#endif
