import CTrailIDevice
import Foundation
import TrailIOSDevice

/// Language and region of the iPhone over the Rust library's lockdown calls, and its time zone read (ABI 17). They take the UDID and the generation's transport,
/// not the generation's handle, so they do not wait for the generation's queue; the library bounds each call.
extension IDeviceGeneration: IOSDeviceRegionalServices {
    func readRegional() async throws -> IOSDeviceRegionalValues {
        let udid = udid
        let transport = TrailIDeviceLibrary.transportCode(info.transport)
        let json = await Self.run { () -> Data? in
            udid.withCString { Self.string(trail_idevice_lockdown_regional_json($0, transport)) }
        }
        guard let json else {
            throw IOSDeviceServiceFailure.unavailable("The physical device library returned nothing.")
        }
        return try IOSDeviceRegionalJSON.decodeValues(json)
    }

    func writeRegional(language: String?, locale: String?) async throws {
        let udid = udid
        let transport = TrailIDeviceLibrary.transportCode(info.transport)
        let json = await Self.run { () -> Data? in
            udid.withCString { udid in
                Self.withOptionalCString(language) { language in
                    Self.withOptionalCString(locale) { locale in
                        Self.string(trail_idevice_lockdown_regional_set_json(udid, transport, language, locale))
                    }
                }
            }
        }
        guard let json else {
            throw IOSDeviceServiceFailure.unavailable("The physical device library returned nothing.")
        }
        try IOSDeviceRegionalJSON.decodeAck(json)
    }

    private static func withOptionalCString<Result>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) -> Result
    ) -> Result {
        guard let value else { return body(nil) }
        return value.withCString { body($0) }
    }
}
