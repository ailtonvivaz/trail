#if canImport(Subprocess) && os(macOS)
    import Foundation

    extension DiagnosticsExporter {
        /// `ditto`, macOS's own archiver: it keeps the folder as the archive's root. Without resource
        /// forks and extended attributes, so a quarantine mark of this Mac does not travel.
        static func archive(folder: URL, to archive: URL) async throws {
            let outcome = await run(
                "/usr/bin/ditto",
                ["-c", "-k", "--norsrc", "--noextattr", "--keepParent", folder.path, archive.path],
                timeout: .seconds(120)
            )
            guard outcome.failure == nil, FileManager.default.fileExists(atPath: archive.path) else {
                throw TrailClientError(
                    code: .internal,
                    message: "The diagnostics archive could not be written.",
                    details: [.init(key: "reason", value: outcome.failure ?? "archive_missing")]
                )
            }
        }
    }
#endif
