import Foundation
import TrailAndroidShared

/// The command that unpacks a downloaded archive on this host.
///
/// Mac: `/usr/bin/bsdtar` for both kinds (libarchive handles ZIP64 and AppleDouble entries; `unzip` and
/// `ditto` fail on the system image). Linux: `bsdtar` when installed, else Info-ZIP `unzip` (Debian and
/// Ubuntu build it with ZIP64) for a zip and `tar` for a `.tar.gz`; both keep the executable bits the SDK
/// binaries need.
package enum AndroidArchiveExtraction {
    package enum Kind: Sendable {
        case zip
        case tarGzip
    }

    package static func command(
        for archive: URL,
        kind: Kind,
        into directory: URL,
        exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) throws(AndroidPackageInstallError) -> AndroidCommand {
        let bsdtar = "/usr/bin/bsdtar"
        if exists(bsdtar) {
            return AndroidCommand(executable: bsdtar, arguments: ["-xf", archive.path, "-C", directory.path])
        }
        #if os(macOS)
            throw .tool(detail: "bsdtar not found at \(bsdtar)")
        #else
            switch kind {
            case .zip:
                let unzip = "/usr/bin/unzip"
                guard exists(unzip) else { throw .tool(detail: "no unzip or bsdtar: install unzip") }
                return AndroidCommand(executable: unzip, arguments: ["-q", "-o", archive.path, "-d", directory.path])
            case .tarGzip:
                let tar = "/usr/bin/tar"
                guard exists(tar) else { throw .tool(detail: "no tar or bsdtar: install tar") }
                return AndroidCommand(executable: tar, arguments: ["-xzf", archive.path, "-C", directory.path])
            }
        #endif
    }
}
