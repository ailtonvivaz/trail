#if os(macOS)
    import Foundation
    import TrailAndroidShared

    // The Mac's own steps: a downloaded package carries Gatekeeper's quarantine, and the emulator's
    // signature is worth a debug line (`sdkmanager` has broken it before).
    extension AndroidPackageInstaller {
        func prepareExtractedPackageForHost(_ folder: URL) async {
            await removeQuarantine(from: folder)
        }

        func checkInstalledPackageOnHost(path: String, destination: URL) async {
            guard path == "emulator" else { return }
            await verifyCodesign(of: destination.appendingPathComponent("emulator"))
        }

        private func removeQuarantine(from folder: URL) async {
            let command = AndroidCommand(
                executable: "/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", folder.path])
            do {
                let result = try await executor.run(command, timeoutNanoseconds: 120 * 1_000_000_000)
                if !result.termination.succeeded {
                    AndroidPackageInstallLog.log.debug(
                        "xattr quarantine removal reported failure",
                        ["termination": .private("\(result.termination)")])
                }
            } catch {
                AndroidPackageInstallLog.log.debug(
                    "xattr quarantine removal could not run", ["error": .error(error)])
            }
        }

        private func verifyCodesign(of binary: URL) async {
            let command = AndroidCommand(
                executable: "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", binary.path])
            do {
                let result = try await executor.run(command, timeoutNanoseconds: 120 * 1_000_000_000)
                AndroidPackageInstallLog.log.debug(
                    "Emulator codesign verification",
                    ["passed": .private(result.termination.succeeded), "stderr": .private(result.standardError)])
            } catch {
                AndroidPackageInstallLog.log.debug(
                    "Emulator codesign verification could not run", ["error": .error(error)])
            }
        }
    }
#endif
