import Foundation
import TrailRuntime

/// Posts guest Darwin notifications (e.g. `com.apple.UIKit.SimulatorShake`) in process through
/// CoreSimulator, so an interaction never pays the `simctl spawn` floor. CoreSimulator is loaded
/// on first use and the booted device resolved once per Session generation.
actor IOSSimulatorGuestNotifier {
    static let shake = "com.apple.UIKit.SimulatorShake"

    private let udid: String
    private let injectedPost: (@Sendable (_ name: String) async throws -> Void)?
    private var frameworks: IOSSimulatorPrivateFrameworks?
    private var device: NSObject?

    /// `post` replaces the live CoreSimulator path in tests.
    init(udid: String, post: (@Sendable (_ name: String) async throws -> Void)? = nil) {
        self.udid = udid
        injectedPost = post
    }

    func post(_ name: String) async throws {
        if let injectedPost {
            return try await injectedPost(name)
        }
        try IOSSimulatorCoreSimulatorDevice.postDarwinNotification(
            name: name,
            device: try liveDevice()
        )
    }

    private func liveDevice() throws -> NSObject {
        if let device { return device }
        if frameworks == nil {
            do {
                frameworks = try IOSSimulatorPrivateFrameworks.loadActive(
                    includingSimulatorKit: false
                )
            } catch {
                throw error.trailError(code: .capabilityUnavailable)
            }
        }
        guard let frameworks else {
            throw TrailError(code: .internal, message: "CoreSimulator was not loaded.")
        }
        let resolved = try IOSSimulatorCoreSimulatorDevice.resolve(
            udid: udid,
            toolchain: frameworks.toolchain,
            requireBooted: true,
            unavailableCode: .capabilityUnavailable
        )
        device = resolved
        return resolved
    }
}
