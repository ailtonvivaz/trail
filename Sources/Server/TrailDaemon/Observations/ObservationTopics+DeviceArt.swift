import Foundation
import TrailRuntime

/// `deviceArt` value: `{"profiles":[…]}`.
struct ObservationDeviceArtValue: Codable, Hashable, Sendable {
    let profiles: [String]
}

extension ObservationTopicRegistry {
    /// `deviceArt` (global, state): the hardware profiles whose shell art Trail downloaded into its
    /// data folder (Android Studio's art from AOSP, for an AVD without a local skin). A frame
    /// request never waits for that download; a client whose frame or fold model was missing the
    /// art resolves it again when its profile appears here. Re-read when a download lands; 300 s
    /// safety for a folder removed outside Trail.
    static func deviceArt(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "deviceArt",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<ObservationDeviceArtValue>(values: {
                SignaledObservationSource(
                    name: "deviceArt",
                    safetyInterval: .seconds(300),
                    debounce: .milliseconds(150),
                    signals: { application.deviceArtChanges() },
                    read: { ObservationDeviceArtValue(profiles: await application.downloadedDeviceArt()) }
                ).values()
            })
        }
    }
}
