import Synchronization
import UniformTypeIdentifiers

/// The commercial name of an Apple device model from its `ProductType` (`iPhone16,1` →
/// "iPhone 15 Pro", `iPad16,3` → "iPad Pro 11-inch (M4)"), as the Mac's own device-model types
/// describe it (the `com.apple.device-model-code` tag class Finder uses for connected devices).
/// `nil` when this Mac does not know the model, such as a device newer than its macOS: the
/// client then shows the `ProductType` itself. Each `ProductType` is looked up once per process:
/// discovery maps the device on every tick.
public enum IOSDeviceModelName {
    static var deviceModelCode: UTTagClass { UTTagClass(rawValue: "com.apple.device-model-code") }
    private static let resolved = Mutex<[String: String?]>([:])

    public static func name(forProductType productType: String?) -> String? {
        guard let productType, !productType.isEmpty else { return nil }
        if let cached = resolved.withLock({ $0[productType] }) { return cached }
        let name = lookUp(productType)
        resolved.withLock { $0[productType] = name }
        return name
    }

    static func lookUp(_ productType: String) -> String? {
        guard let type = UTType(tag: productType, tagClass: deviceModelCode, conformingTo: nil),
              !type.isDynamic,
              let description = type.localizedDescription,
              !description.isEmpty
        else { return nil }
        return description
    }
}
