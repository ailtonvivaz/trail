import SwiftUI
import TrailClient
import TrailLogging
import TrailMedia

@main
@MainActor
struct TrailDesktopApp: App {
    @NSApplicationDelegateAdaptor(DesktopAppDelegate.self) private var delegate

    init() {
        // Before anything can log. Under test the app logs to the unified log only, so a test
        // run never writes into the developer's own log file.
        TrailProcessLogging.installPlatformLog()
        let configuration = TrailClientConfiguration.developmentDefault()
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            TrailProcessLogging.addLogFile(
                process: .desktop,
                dataDirectory: configuration.dataDirectory,
                logsDirectory: configuration.logsDirectory
            )
        }
        // A Pixel Fold's 3D model reads the device art the daemon of this build downloaded there.
        AndroidFoldArt.register(dataDirectory: configuration.dataDirectory)
        let info = Bundle.main.infoDictionary
        DesktopLog.application.notice("Trail Desktop started", [
            "version": .private(info?["CFBundleShortVersionString"] as? String ?? "unknown"),
            "build": .private(info?["CFBundleVersion"] as? String ?? "unknown"),
            "os": .private(ProcessInfo.processInfo.operatingSystemVersionString),
        ])
    }

    var body: some Scene {
        // One main window, not a WindowGroup: no ⌘N duplicates. It opens itself at launch (the
        // delegate closes it again when a capture opened the app alone) and reopens through
        // `MainWindowBridge` from the Dock, the menu bar and links.
        Window("app.title", id: MainWindowScene.id) {
            MainWindowView(state: delegate.state, navigation: delegate.navigation, onboarding: delegate.onboarding)
        }
        .defaultSize(width: 1_280, height: 800)
        // About Trail and its Acknowledgments: own windows, opened from the app menu and from each other.
        Window("about.title", id: AboutWindowScene.about) {
            AboutView()
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        Window("acknowledgments.title", id: AboutWindowScene.acknowledgments) {
            AcknowledgmentsView()
        }
        .defaultSize(width: 560, height: 640)
        // Detached device windows, Captures and Settings are AppKit windows: this scene only
        // carries the menu bar.
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("settings.menu_item") {
                    delegate.showSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                if AppUpdater.shared.isEnabled {
                    Button("command.check_for_updates") {
                        AppUpdater.shared.checkForUpdates()
                    }
                    .disabled(!AppUpdater.shared.canCheckForUpdates)
                }
            }
            TrailDesktopCommands(
                state: delegate.state,
                showCaptures: { delegate.capturesWindow.show() },
                showWelcome: { delegate.showOnboarding(restart: true) }
            )
        }
    }
}
