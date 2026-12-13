import Foundation

public enum TrailInstallationChannel: String, Codable, CaseIterable, Sendable {
    case homebrew
    case app
    case standalone

    private static let releases = "https://github.com/ailtonvivaz/Trail/releases"

    /// Where a person downloads a newer Trail (the phase 0 update path of the Desktop).
    public static let releasesURL = URL(string: releases)!

    public static func detect(executable: URL?) -> Self {
        let components = executable?.resolvingSymlinksInPath().pathComponents ?? []
        if isBrewInstallation(components, in: "Cellar") || isBrewInstallation(components, in: "Caskroom") {
            return .homebrew
        }
        if components.count >= 4,
           Array(components.suffix(3).dropLast()) == ["Contents", "MacOS"],
           components[components.count - 4].lowercased().hasSuffix(".app") {
            return .app
        }
        return .standalone
    }

    /// The enclosing `.app` of an executable inside one (`…/Trail.app/Contents/MacOS/trail` →
    /// `…/Trail.app`), symlinks resolved; nil outside an app bundle.
    public static func appBundle(executable: URL?) -> URL? {
        guard let resolved = executable?.resolvingSymlinksInPath() else { return nil }
        let components = resolved.pathComponents
        guard components.count >= 4,
              Array(components.suffix(3).dropLast()) == ["Contents", "MacOS"],
              components[components.count - 4].lowercased().hasSuffix(".app")
        else { return nil }
        return resolved.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The `trail` Homebrew keeps linked across upgrades (`<prefix>/bin/trail`) for an executable inside its
    /// Cellar or Caskroom; `nil` for any other installation.
    public static func homebrewStablePath(executable: URL?) -> String? {
        let components = executable?.resolvingSymlinksInPath().pathComponents ?? []
        for directory in ["Cellar", "Caskroom"] {
            guard let index = zip(components, components.dropFirst()).enumerated()
                .first(where: { $0.element.0 == directory && $0.element.1 == TrailProduct.formulaName })?.offset
            else { continue }
            let prefix = components[..<index]
            return NSString.path(withComponents: Array(prefix) + ["bin", TrailProduct.commandName])
        }
        return nil
    }

    public func updateInstruction(executable: URL?) -> String {
        switch self {
        case .homebrew:
            let components = executable?.resolvingSymlinksInPath().pathComponents ?? []
            let option = Self.isBrewInstallation(components, in: "Caskroom") ? "--cask " : ""
            return "brew upgrade \(option)\(TrailProduct.formulaName)"
        case .app, .standalone:
            return "Download the latest release from \(Self.releases)"
        }
    }

    private static func isBrewInstallation(_ components: [String], in directory: String) -> Bool {
        zip(components, components.dropFirst()).contains {
            $0 == directory && $1 == TrailProduct.formulaName
        }
    }
}
