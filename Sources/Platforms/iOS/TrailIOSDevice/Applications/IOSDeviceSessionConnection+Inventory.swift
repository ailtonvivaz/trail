import Foundation
import TrailLogging
import TrailRuntime

/// The application inventory of a physical iPhone as a push: installd's Darwin notifications, relayed by the
/// generation's notification channel, each become one "read again" signal for the `applications` topic.
extension IOSDeviceSessionConnection: ApplicationInventoryChangeObserving {
    public func applicationInventoryChanges() async throws -> AsyncStream<Void> {
        try await IOSDeviceApplicationInventorySignals.changes(services: deviceServices(), udid: udid)
    }
}

enum IOSDeviceApplicationInventorySignals {
    /// The notifications installd posts when an app is installed (or updated) and when one is removed.
    static let notificationNames = [
        "com.apple.mobile.application_installed",
        "com.apple.mobile.application_uninstalled",
    ]

    /// One signal per relayed notification; the stream finishes when the channel ends (the generation went away, the
    /// device left) and the observer opens it again. Dropping the stream closes the channel. A device that does not
    /// offer the channel fails the subscribe, and the topic keeps its safety read.
    static func changes(services: any IOSDeviceServices, udid: String) async throws -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let logger = IOSDeviceSessionConnection.logger
        let channel: any IOSDeviceChannel
        do {
            channel = try await services.openNotifications(notificationNames) { event in
                switch event {
                case .element(let data):
                    do {
                        let notification = try IOSDeviceServicesJSON.decodeNotification(data)
                        guard notificationNames.contains(notification.name) else { return }
                    } catch {
                        // An unreadable relay still means something may have changed: signal, and say so.
                        logger.debug(
                            "physical device application notification unreadable",
                            ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                        )
                    }
                    continuation.yield()
                case .ended(let failure):
                    if let failure {
                        logger.debug(
                            "physical device application notifications ended with a failure",
                            ["device": .id(udid), "error.type": .type(of: failure), "error": .error(failure)]
                        )
                    } else {
                        logger.debug("physical device application notifications ended", ["device": .id(udid)])
                    }
                    continuation.finish()
                case .issue(let description):
                    logger.debug(
                        "physical device application notification event not understood",
                        ["device": .id(udid), "detail": .private(description)]
                    )
                }
            }
        } catch {
            logger.debug(
                "physical device application notifications could not open",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This physical device does not push application changes.",
                details: [.init(key: "reason", value: "application_changes_unavailable")]
            )
        }
        continuation.onTermination = { _ in
            Task {
                do {
                    try await channel.close()
                } catch {
                    logger.debug(
                        "physical device application notification channel close failed",
                        ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                    )
                }
            }
        }
        return stream
    }
}
