import Foundation
import TrailClient

/// The hardware family a device row draws, from the device's hardware model; the name decides
/// only for a device whose platform does not say its model.
public enum DeviceFamily: Hashable, Sendable {
    case phone
    case foldable
    case tablet
    case watch
    case tv
    case vision

    /// The family of a device: its hardware model's, else the one its name suggests.
    public init(hardwareModel: String?, deviceName: String) {
        if let family = DeviceFamily(hardwareModel: hardwareModel) {
            self = family
        } else {
            self = DeviceFamily(deviceName: deviceName)
        }
    }

    /// The family a hardware model names: an iOS device type
    /// (`com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5`) or an Android AVD's
    /// `hw.device.name` (`pixel_9_pro_fold`). Nil for a model it does not know.
    public init?(hardwareModel: String?) {
        guard let hardwareModel, !hardwareModel.isEmpty else { return nil }
        let iOSPrefix = "com.apple.CoreSimulator.SimDeviceType."
        if hardwareModel.hasPrefix(iOSPrefix) {
            let type = hardwareModel.dropFirst(iOSPrefix.count)
            if type.hasPrefix("iPhone-Duo") { self = .foldable }
            else if type.hasPrefix("iPhone") { self = .phone }
            else if type.hasPrefix("iPad") { self = .tablet }
            else if type.hasPrefix("Apple-Watch") { self = .watch }
            else if type.hasPrefix("Apple-TV") { self = .tv }
            else if type.hasPrefix("Apple-Vision") { self = .vision }
            else { return nil }
            return
        }
        // Android: only the Pixel Fold family has two real panels; the generic foldable and
        // resizable profiles are one display the host crops, so they stay phones.
        switch hardwareModel {
        case "pixel_fold", "pixel_9_pro_fold", "pixel_10_pro_fold": self = .foldable
        case _ where hardwareModel.contains("tablet"): self = .tablet
        case _ where hardwareModel.hasPrefix("wearos"): self = .watch
        case _ where hardwareModel.hasPrefix("tv_"): self = .tv
        default: self = .phone
        }
    }

    /// The family a device name suggests, for a device whose platform does not say its model.
    public init(deviceName: String) {
        let name = deviceName.lowercased()
        if name.contains("duo") || name.contains("fold") { self = .foldable }
        else if name.contains("ipad") || name.contains("tablet") { self = .tablet }
        else if name.contains("watch") || name.contains("wear") { self = .watch }
        else if name.contains("apple tv") || name.contains(" tv") { self = .tv }
        else if name.contains("vision") { self = .vision }
        else { self = .phone }
    }

    public func systemImage(on platform: DevicePlatform) -> String {
        switch self {
        case .phone: platform == .android ? "trail.android-phone" : "trail.iphone"
        case .foldable: platform == .android ? "trail.fold-closed" : "trail.duo-closed"
        case .tablet: "trail.tablet"
        case .watch: "applewatch"
        case .tv: "appletv"
        case .vision: "visionpro"
        }
    }
}
