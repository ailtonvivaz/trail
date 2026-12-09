import Foundation
import TrailLogging
import TrailRuntime

/// The accessibility settings of a physical iPhone as a push (2.3): the accessibility cache's Darwin notification,
/// relayed by the generation's notification channel, becomes one "read again" signal. Proven on a device only for
/// turning VoiceOver on, so the signal may miss other changes. VoiceOver itself has its own push
/// (`IOSDeviceVoiceOverObservation`, `cache.vot`, once per toggle): its change signal fires after the state was read
/// again, and is merged in, so the `screenReader` topic needs no timer on a physical device.
extension IOSDeviceSessionConnection: SystemSettingsChangeObserving {
    public func systemSettingsChanges() async throws -> AsyncStream<Void> {
        let voiceOver = await IOSDeviceVoiceOverObservation.attached(to: self).changes()
        do {
            let settings = try await IOSDeviceSettingsSignals.changes(services: deviceServices(), udid: udid)
            return IOSDeviceSettingsSignals.merged(settings, voiceOver)
        } catch {
            // VoiceOver's push does not depend on the settings channel: the `screenReader` topic has no timer on a
            // physical device and must keep it. The accessibility settings keep their poll exception either way.
            Self.logger.debug(
                "settings signal unavailable; VoiceOver push only",
                ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
            )
            return voiceOver
        }
    }
}

enum IOSDeviceSettingsSignals {
    static let notificationNames = ["com.apple.accessibility.cache.app.ax"]

    /// One stream that signals when either does. It finishes with `primary` (the settings channel: the observer opens
    /// it again); `secondary` ending leaves `primary` in charge. Dropping it cancels both relays.
    static func merged(_ primary: AsyncStream<Void>, _ secondary: AsyncStream<Void>) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relays = [
            Task {
                for await _ in primary { continuation.yield() }
                continuation.finish()
            },
            Task {
                for await _ in secondary { continuation.yield() }
            },
        ]
        continuation.onTermination = { @Sendable _ in
            for relay in relays { relay.cancel() }
        }
        return stream
    }

    /// One signal per relayed notification; the stream finishes when the channel ends. Dropping it closes the
    /// channel. A failure to open is a debug log and a `capabilityUnavailable`: no signal, the exception polls.
    static func changes(services: any IOSDeviceServices, udid: String) async throws -> AsyncStream<Void> {
        try await IOSDeviceChannelSignal.stream(
            label: "settings",
            udid: udid,
            unavailableReason: "settings_changes_unavailable",
            unavailableMessage: "This physical device does not push settings changes."
        ) { events in
            try await services.openNotifications(notificationNames, events: events)
        }
    }
}

/// An open event channel of a physical iPhone as a "read again" signal: every element is one yield (the readers read
/// everything again), the stream finishes with the channel, and dropping it closes the channel.
enum IOSDeviceChannelSignal {
    static func stream(
        label: String,
        udid: String,
        unavailableReason: String,
        unavailableMessage: String,
        open: @Sendable (@escaping @Sendable (IOSDeviceChannelEvent) -> Void) async throws -> any IOSDeviceChannel
    ) async throws -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let logger = IOSDeviceSessionConnection.logger
        let channel: any IOSDeviceChannel
        do {
            channel = try await open { event in
                switch event {
                case .element:
                    continuation.yield()
                case .ended(let failure):
                    if let failure {
                        logger.debug(
                            "physical device signal channel ended with a failure",
                            ["device": .id(udid), "label": .private(label), "error.type": .type(of: failure), "error": .error(failure)]
                        )
                    }
                    continuation.finish()
                case .issue(let description):
                    logger.debug(
                        "physical device signal channel event not understood",
                        ["device": .id(udid), "label": .private(label), "detail": .private(description)]
                    )
                }
            }
        } catch {
            logger.debug(
                "physical device signal channel could not open",
                ["device": .id(udid), "label": .private(label), "error.type": .type(of: error), "error": .error(error)]
            )
            throw TrailError(
                code: .capabilityUnavailable,
                message: unavailableMessage,
                details: [.init(key: "reason", value: unavailableReason)]
            )
        }
        continuation.onTermination = { _ in
            Task {
                do {
                    try await channel.close()
                } catch {
                    logger.debug(
                        "physical device signal channel close failed",
                        ["device": .id(udid), "label": .private(label), "error.type": .type(of: error), "error": .error(error)]
                    )
                }
            }
        }
        return stream
    }
}

/// The language, region and time zone of a physical iPhone as a push: the device's syslog, filtered in the library,
/// tells when any of them changed (the Settings app, a shell, Trail). The notification proxy relays none of them.
extension IOSDeviceSessionConnection: RegionalSettingsChangeObserving {
    public func regionalSettingsChanges() async throws -> AsyncStream<Void> {
        let services = try deviceServices()
        return try await IOSDeviceChannelSignal.stream(
            label: "regional",
            udid: udid,
            unavailableReason: "regional_changes_unavailable",
            unavailableMessage: "This physical device does not push regional changes."
        ) { events in
            try await services.openRegionalWatch(events: events)
        }
    }
}
