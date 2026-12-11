#if !canImport(Darwin) && !canImport(Glibc)
    import Dispatch

    // No folder watching on this host (Windows) yet.
    extension DirectoryChangeWatcher {
        static func makeSource(
            path: String, events: Events, queue: DispatchQueue, handler: @escaping @Sendable (Events) -> Void
        ) throws(Failure) -> any DispatchSourceProtocol {
            throw Failure(path: path, errno: nil)
        }
    }
#endif
