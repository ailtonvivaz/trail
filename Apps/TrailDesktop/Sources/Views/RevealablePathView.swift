import AppKit
import Foundation
import SwiftUI

/// Formats local filesystem paths for display in Trail Desktop:
/// - Strips `/Contents/Developer` from `.app` bundles (matching Xcode Locations).
/// - Shortens the current user's home directory to `~`.
/// Keeps the full filesystem `URL` so clicking the trailing arrow reveals the exact item in Finder.
enum DesktopDisplayPath {
    struct Formatted: Equatable, Sendable {
        let display: String
        let revealURL: URL
    }

    static func format(
        _ rawPath: String,
        homePath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Formatted {
        var resolvedPath = rawPath
        while resolvedPath.count > 1 && resolvedPath.hasSuffix("/") {
            resolvedPath.removeLast()
        }

        // Xcode's developer directory lives inside `<Xcode>.app/Contents/Developer`; show the `.app`.
        if resolvedPath.hasSuffix(".app/Contents/Developer") {
            resolvedPath = String(resolvedPath.dropLast("/Contents/Developer".count))
        }

        let revealURL = URL(fileURLWithPath: resolvedPath)
        var display = resolvedPath
        let normalizedHome = homePath.hasSuffix("/") && homePath.count > 1
            ? String(homePath.dropLast())
            : homePath
        if !normalizedHome.isEmpty {
            if display == normalizedHome {
                display = "~"
            } else if display.hasPrefix(normalizedHome + "/") {
                display = "~" + display.dropFirst(normalizedHome.count)
            }
        }
        return Formatted(display: display, revealURL: revealURL)
    }
}

/// Standard Trail Desktop path row line: shortened path + inline tinted `→` button that reveals
/// the item in Finder (`NSWorkspace.shared.activateFileViewerSelecting`).
struct RevealablePathView: View {
    let path: String
    var suffix: String? = nil
    var font: Font = .callout

    var body: some View {
        let formatted = DesktopDisplayPath.format(path)
        HStack(spacing: 5) {
            Text(verbatim: suffix.map { "\(formatted.display) · \($0)" } ?? formatted.display)
                .font(font)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(Text(verbatim: formatted.revealURL.path))
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([formatted.revealURL])
            } label: {
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tint)
            .help("settings.action.show_in_finder")
            .accessibilityLabel(Text("settings.action.show_in_finder"))
        }
    }
}
