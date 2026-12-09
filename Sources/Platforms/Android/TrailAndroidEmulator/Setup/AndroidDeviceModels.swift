import Foundation
import TrailRuntime

/// A hardware profile Trail can create an AVD for and frame: the Pixels that have an official AOSP
/// device-art skin (`device-art-resources/<id>`, see `AndroidSkinFetcher`) and a mirror frame.
package struct AndroidDeviceModel: Sendable, Equatable {
    package var id: String
    package var name: String
    package var screenWidth: Int
    package var screenHeight: Int
    package var density: Int
}

/// Screen size and density come from Android Studio's hardware profiles (the `<d:device>` entries
/// of `tools.sdklib.jar`, which `AndroidDeviceProfileCatalog` reads for names) and the Pixel tech
/// specs. The AVD writer sets `hw.lcd.*` from them; nothing else in the profile is reproduced.
///
/// `pixel_9_pro_fold` is the unfolded inner display (2076x2152 at 390 dpi): the AVD is created
/// without the fold's hinge configuration, so it runs as one large screen.
package enum AndroidDeviceModels {
    /// Newest first. The Pixel 9 is the default.
    package static let all: [AndroidDeviceModel] = [
        AndroidDeviceModel(id: "pixel_9", name: "Pixel 9", screenWidth: 1080, screenHeight: 2424, density: 420),
        AndroidDeviceModel(id: "pixel_9_pro", name: "Pixel 9 Pro", screenWidth: 1280, screenHeight: 2856, density: 495),
        AndroidDeviceModel(
            id: "pixel_9_pro_fold", name: "Pixel 9 Pro Fold",
            screenWidth: 2076, screenHeight: 2152, density: 390),
        AndroidDeviceModel(id: "pixel_8", name: "Pixel 8", screenWidth: 1080, screenHeight: 2400, density: 420),
        AndroidDeviceModel(
            id: "pixel_tablet", name: "Pixel Tablet", screenWidth: 2560, screenHeight: 1600, density: 276),
    ]

    package static func model(id: String) -> AndroidDeviceModel? {
        all.first { $0.id == id }
    }

    package static var catalogModels: [PlatformSetupModel] {
        all.map { PlatformSetupModel(id: $0.id, name: $0.name) }
    }

    /// An AVD id from a name people typed: anything outside `A-Z a-z 0-9 . _ -` becomes `_`.
    package static func avdIdentifier(from displayName: String) -> String {
        let mapped = displayName.map { character -> Character in
            character.isASCII && (character.isLetter || character.isNumber || "._-".contains(character))
                ? character : "_"
        }
        let text = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return text.isEmpty ? "Trail_Device" : text
    }
}
