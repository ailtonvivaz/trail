import Foundation
import Observation
import TrailLogging

/// React Native inspection of the selected app, as the daemon sees it.
///
/// Read by Info while it is on screen. Metro can start or stop at any time, so the status follows
/// the daemon's `reactNative` observation instead of one read; a failed reading keeps the last
/// answer and is logged.
@MainActor
@Observable
final class ReactNativeController {
    private(set) var status: DesktopReactNativeStatus?
    private(set) var applicationID: String?

    /// Trail only knows an app is React Native when its Metro lists it. `noMetro` and
    /// `targetNotFound` are also what any native app answers, so they show nothing.
    var isReactNativeApp: Bool {
        switch status?.state {
        case .connected, .ambiguousTarget, .displaced: true
        case .noMetro, .targetNotFound, nil: false
        }
    }

    /// The app's network is readable from its JavaScript (no proxy): Network is offered for it even
    /// on a device with no proxy channel (a physical one), where the device's own network is not.
    var offersJavaScriptNetwork: Bool {
        status?.state == .connected || status?.state == .displaced
    }

    private let deviceID: String
    private let service: any DesktopNetworkServicing

    init(deviceID: String, service: any DesktopNetworkServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    /// Follows the status until cancelled (the view's task ends): the current answer, then every
    /// change the daemon sees. The client below reconnects by itself; nothing here re-reads.
    func observe(applicationID: String?) async {
        if applicationID != self.applicationID {
            self.applicationID = applicationID
            status = nil
        }
        guard let applicationID else { return }
        let observation = await service.observeReactNativeStatus(deviceID: deviceID, applicationID: applicationID)
        do {
            for try await observed in observation {
                switch observed {
                case let .value(.success(status)):
                    guard applicationID == self.applicationID else { continue }
                    self.status = status
                case let .value(.failure(error)):
                    DesktopLog.tools.debug("React Native status unavailable: \(error: error)")
                case let .stale(error):
                    DesktopLog.tools.debug("React Native status stale while the client reconnects: \(error: error)")
                case .current, .gap:
                    break
                }
            }
        } catch {
            DesktopLog.tools.debug("React Native status observation ended: \(error: error)")
        }
    }

    /// The user takes the app back from the debugger that took it. The Tools reading it
    /// reattach on their own; the topic's next reading confirms it.
    @discardableResult
    func reconnect() async -> Bool {
        guard let applicationID else { return false }
        do {
            let status = try await service.reconnectReactNative(deviceID: deviceID, applicationID: applicationID)
            guard applicationID == self.applicationID else { return false }
            self.status = status
            return true
        } catch {
            DesktopLog.tools.debug("React Native reconnect failed: \(error: error)")
            return false
        }
    }
}
