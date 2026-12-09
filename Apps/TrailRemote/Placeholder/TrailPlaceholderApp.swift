import SwiftUI

/// The first build sent to TestFlight's Beta App Review: the same bundle id and version as
/// Trail Remote, with a single screen. Later builds of the same version ship the real app.
@main
struct TrailPlaceholderApp: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.system(size: 56))
                    .foregroundStyle(.tint)
                Text("placeholder.title")
                    .font(.largeTitle.bold())
                Text("placeholder.message")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(32)
        }
    }
}
