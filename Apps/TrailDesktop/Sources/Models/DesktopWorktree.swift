import Foundation

/// Which worktree a development build of Trail comes from, so several lanes' Desktops can be told
/// apart. Debug only: the Info.plist's `TrailWorktree` (the worktree slug from
/// Generated/Worktree.xcconfig; empty in Release, where this is nil).
enum DesktopWorktree {
    static let infoKey = "TrailWorktree"

    /// This build's worktree; nil in Release.
    static let current: String? = name(in: .main)

    /// How this Desktop names itself to the daemon, so another mirror (Trail Remote on the user's
    /// iPhone, another Desktop) shows who it is: the Mac's name, the one Trail Remote lists the Mac
    /// by; a development build adds its worktree slug. Data, never localized.
    /// Read once: `Host` lookups are slow, and the client is built with a fixed name anyway.
    static let clientName: String = clientName(macName: Host.current().localizedName, worktree: current)

    /// The daemon keeps at most this many UTF-8 bytes of a name (`SessionClientName.maximumBytes`).
    static let maximumNameBytes = 64

    static func clientName(macName: String?, worktree: String?) -> String {
        let mac = macName.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        switch (mac, worktree) {
        case let (mac?, worktree?):
            // The slug tells lanes apart: the Mac's name is what gets shortened to fit.
            let suffix = " · \(worktree)"
            let room = max(0, maximumNameBytes - suffix.utf8.count)
            var shortened = ""
            for character in mac {
                guard shortened.utf8.count + String(character).utf8.count <= room else { break }
                shortened.append(character)
            }
            let head = shortened.trimmingCharacters(in: .whitespaces)
            return head.isEmpty ? "Trail\(suffix)" : head + suffix
        case let (mac?, nil): return mac
        case let (nil, worktree?): return "Trail · \(worktree)"
        case (nil, nil): return "Trail Desktop"
        }
    }

    static func name(in bundle: Bundle) -> String? {
        guard let value = bundle.object(forInfoDictionaryKey: infoKey) as? String, !value.isEmpty else {
            return nil
        }
        return value
    }

    /// The worktree of the Trail whose daemon runs `executable`: the app bundle around it (its
    /// Info.plist), else a SwiftPM build inside a worktree (`<worktree>/Executables/.build/…`). Nil for a
    /// release install or a path that says neither.
    static func name(ofExecutable executable: String) -> String? {
        if let app = appBundlePath(containing: executable), let bundle = Bundle(path: app) {
            return name(in: bundle)
        }
        return swiftPMWorktree(ofExecutable: executable)
    }

    static func appBundlePath(containing executable: String) -> String? {
        guard let range = executable.range(of: ".app/") else { return nil }
        return String(executable[..<range.lowerBound]) + ".app"
    }

    static func swiftPMWorktree(ofExecutable executable: String) -> String? {
        let components = URL(fileURLWithPath: executable).pathComponents
        guard let build = components.firstIndex(of: ".build"), build >= 2,
            components[build - 1] == "Executables"
        else {
            return nil
        }
        return components[build - 2]
    }
}
