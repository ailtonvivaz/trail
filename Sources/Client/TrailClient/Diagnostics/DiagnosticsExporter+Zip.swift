#if canImport(Subprocess) && !os(macOS)
    import Foundation
    import TrailHost
    import TrailInstallation

    extension DiagnosticsExporter {
        /// `zip` off the Mac, run from the folder's parent so the folder is the archive's root (as
        /// `ditto --keepParent` does); `-X` leaves out the host's extra file attributes. Paths go to
        /// the shell as arguments, never inside the command text.
        static func archive(folder: URL, to archive: URL) async throws {
            let zip = "/usr/bin/zip"
            guard FileManager.default.isExecutableFile(atPath: zip) else {
                throw TrailClientError(
                    code: .capabilityUnavailable,
                    message: "The diagnostics archive needs zip on \(TrailHostWording.thisHost) (package zip).",
                    details: [.init(key: "reason", value: "zip_missing")]
                )
            }
            let outcome = await run(
                "/bin/sh",
                [
                    "-c", "cd \"$1\" && exec \"$2\" -r -q -X \"$3\" \"$4\"", "sh",
                    folder.deletingLastPathComponent().path, zip, archive.path, folder.lastPathComponent,
                ],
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
