#if !canImport(CoreImage) && !(canImport(QRCodeGenerator) && canImport(PNG))
    import Foundation
    import TrailHost

    // Neither CoreImage (the Mac) nor the portable encoder (`+Portable`, Linux): no QR on this host.
    extension PhysicalDevicePairingQRCode {
        public init(payload: String) throws {
            guard !payload.isEmpty else { throw Failure.emptyPayload }
            throw Self.unavailableOnHost()
        }

        public func pngData(scale: Int = 8) throws -> Data {
            throw Self.unavailableOnHost()
        }

        private static func unavailableOnHost() -> TrailClientError {
            TrailClientError(
                code: .capabilityUnavailable,
                message: "Pairing by QR code is not available on \(TrailHostWording.thisHost)."
            )
        }
    }
#endif
