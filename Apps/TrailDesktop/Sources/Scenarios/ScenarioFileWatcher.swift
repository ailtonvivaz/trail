import Foundation

/// Tells when a file may have changed: written in place, or replaced by a save that writes another
/// file and renames it over (most editors and agents). Watches the folder too, so a file that went
/// away and came back is seen.
@MainActor
final class ScenarioFileWatcher {
    private let url: URL
    private let changed: @MainActor () -> Void
    private var file: (any DispatchSourceFileSystemObject)?
    private var folder: (any DispatchSourceFileSystemObject)?
    private var pending: Task<Void, Never>?

    init(url: URL, changed: @escaping @MainActor () -> Void) {
        self.url = url
        self.changed = changed
        folder = watch(url.deletingLastPathComponent(), mask: .write)
        file = watch(url, mask: [.write, .extend, .rename, .delete])
    }

    func stop() {
        pending?.cancel()
        file?.cancel()
        folder?.cancel()
        (file, folder) = (nil, nil)
    }

    private func watch(
        _ url: URL,
        mask: DispatchSource.FileSystemEvent
    ) -> (any DispatchSourceFileSystemObject)? {
        let descriptor = Darwin.open(url.path, O_EVTONLY)
        guard descriptor >= 0 else {
            DesktopLog.runtime.debug("Scenario file not watched errno=\(errno, privacy: .public)")
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: mask, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.noticed() }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        return source
    }

    /// A save is several events: one call once they settle, on the file that is there by then.
    private func noticed() {
        pending?.cancel()
        pending = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard let self else { return }
            file?.cancel()
            file = watch(url, mask: [.write, .extend, .rename, .delete])
            changed()
        }
    }
}
