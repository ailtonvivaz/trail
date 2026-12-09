import Foundation

/// Where an adb binary lives. Revisioned: in a real SDK `platform-tools` folder (Android Studio's SDK,
/// Homebrew's `android-platform-tools` cask, Google's zip). Such a folder has a `source.properties` with a
/// `Pkg.Revision`; Google's own file may omit `Pkg.Path`, and then the folder must be named `platform-tools`.
/// Loose: a community build or a manual copy, with no folder and no revision.
public enum AndroidAdbInstallation: Sendable, Hashable {
    case revisioned(folder: String, revision: String)
    case loose

    public var revision: String? {
        if case let .revisioned(_, revision) = self { return revision }
        return nil
    }

    /// Follows symlinks (Homebrew's `bin/adb` points into the Caskroom) and reads the folder next to the
    /// real binary. A broken symlink or an unreadable folder is loose.
    public static func inspect(executablePath: String) -> AndroidAdbInstallation {
        let resolved = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        let folder = resolved.deletingLastPathComponent()
        let properties = folder.appendingPathComponent("source.properties")
        guard let text = try? String(contentsOf: properties, encoding: .utf8) else { return .loose }
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            values[key] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        guard values["Pkg.Path"] ?? folder.lastPathComponent == "platform-tools", let revision = values["Pkg.Revision"], !revision.isEmpty
        else { return .loose }
        return .revisioned(folder: folder.path, revision: revision)
    }
}
