import Foundation
import OpenAPIRuntime
import TrailCoreAPI

/// Validated descriptor kept internal until every content-addressed layer is present.
struct DeviceFrameWireDescriptor: Sendable {
    struct Layer: Sendable {
        let role: DeviceFrameLayerRole
        let maskPolarity: DeviceFrameMaskPolarity?
        let pixelSize: ScreenPixelSize
        let sourceRect: ScreenRect
        let destinationRect: ScreenRect
        let contentType: String
        let sha256: String
        let byteCount: Int
    }

    let deviceID: String
    let sessionID: String?
    let generation: UInt64?
    let resolvedAtMonotonicNanoseconds: UInt64
    let sourceRevision: String
    let revision: String
    let screenGeometry: ScreenGeometry
    let frameSize: ScreenPixelSize
    let displayRect: ScreenRect
    let cornerRadii: DeviceFrameCornerRadii
    let layers: [Layer]
    let buttons: [DeviceFrameButton]
    let metadata: ResponseMetadata
}

enum DeviceFrameWireMapper {
    static let maximumLayers = 8
    static let maximumAssetBytes = 32 * 1_024 * 1_024
    static let maximumTotalAssetBytes = 64 * 1_024 * 1_024

    static func descriptor(
        _ source: Components.Schemas.DeviceFrameDescriptor
    ) throws -> DeviceFrameWireDescriptor {
        // A live frame names its Session and generation together; a Session-less shell names
        // neither.
        let generation: UInt64?
        switch (source.sessionId, source.generation) {
        case let (sessionID?, rawGeneration?):
            guard isCanonicalIdentifier(sessionID),
                  let exact = UInt64(exactly: rawGeneration), exact > 0
            else { throw invalid("descriptor.provenance") }
            generation = exact
        case (nil, nil):
            generation = nil
        default:
            throw invalid("descriptor.provenance")
        }
        guard isCanonicalIdentifier(source.deviceId),
              let resolvedAt = UInt64(exactly: source.resolvedAtMonotonicNanoseconds),
              isBoundedNonEmpty(source.sourceRevision, maximumBytes: 256),
              isCanonicalDigest(source.revision),
              !source.layers.isEmpty,
              source.layers.count <= maximumLayers
        else {
            throw invalid("descriptor.provenance")
        }

        let screenGeometry = try GeneratedModelMapper.screenGeometry(source.screenGeometry)
        let frameSize = try pixelSize(source.frameSize, field: "descriptor.frameSize")
        let displayRect = try rect(
            source.displayRect,
            field: "descriptor.displayRect",
            requiresArea: true,
            maximumWidth: Double(frameSize.width),
            maximumHeight: Double(frameSize.height)
        )
        let cornerRadii = try radii(source.cornerRadii, displayRect: displayRect)
        var totalByteCount = 0
        var layers: [DeviceFrameWireDescriptor.Layer] = []
        layers.reserveCapacity(source.layers.count)
        for layer in source.layers {
            layers.append(
                try mapLayer(
                    layer,
                    frameSize: frameSize,
                    totalByteCount: &totalByteCount
                )
            )
        }
        guard layers.contains(where: { $0.role != .displayMask }) else {
            throw invalid("descriptor.layers.shell")
        }
        let buttons = try (source.buttons ?? []).map { button in
            guard let mapped = HardwareButton(rawValue: button.button.rawValue) else {
                throw invalid("descriptor.buttons.button")
            }
            return DeviceFrameButton(
                button: mapped,
                rect: try rect(
                    button.rect,
                    field: "descriptor.buttons.rect",
                    requiresArea: true,
                    maximumWidth: Double(frameSize.width),
                    maximumHeight: Double(frameSize.height)
                ),
                artwork: try button.artwork.map { try artwork($0, frameSize: frameSize) }
            )
        }

        return DeviceFrameWireDescriptor(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            resolvedAtMonotonicNanoseconds: resolvedAt,
            sourceRevision: source.sourceRevision,
            revision: source.revision,
            screenGeometry: screenGeometry,
            frameSize: frameSize,
            displayRect: displayRect,
            cornerRadii: cornerRadii,
            layers: layers,
            buttons: buttons,
            metadata: try GeneratedModelMapper.metadata(source.metadata)
        )
    }

    static func materialize(
        _ descriptor: DeviceFrameWireDescriptor,
        assets: [Data]
    ) throws -> DeviceFrame {
        guard assets.count == descriptor.layers.count else {
            throw invalid("materialize.layerCount")
        }
        let layers = try zip(descriptor.layers, assets).map { descriptor, data in
            guard data.count == descriptor.byteCount,
                  ScreenshotWireMapper.sha256(data) == descriptor.sha256
            else {
                throw invalid("materialize.asset")
            }
            return DeviceFrameLayer(
                role: descriptor.role,
                maskPolarity: descriptor.maskPolarity,
                pixelSize: descriptor.pixelSize,
                sourceRect: descriptor.sourceRect,
                destinationRect: descriptor.destinationRect,
                contentType: descriptor.contentType,
                data: data,
                sha256: descriptor.sha256
            )
        }
        return DeviceFrame(
            deviceID: descriptor.deviceID,
            sessionID: descriptor.sessionID,
            generation: descriptor.generation,
            resolvedAtMonotonicNanoseconds: descriptor.resolvedAtMonotonicNanoseconds,
            sourceRevision: descriptor.sourceRevision,
            revision: descriptor.revision,
            screenGeometry: descriptor.screenGeometry,
            frameSize: descriptor.frameSize,
            displayRect: descriptor.displayRect,
            cornerRadii: descriptor.cornerRadii,
            layers: layers,
            buttons: descriptor.buttons,
            metadata: descriptor.metadata
        )
    }

    static func asset(
        _ response: Operations.ReadDeviceFrameAsset.Output.Ok,
        expected: DeviceFrameWireDescriptor.Layer,
        deviceID: String,
        revision: String
    ) async throws -> Data {
        let headers = response.headers
        let returnedDeviceID: String = try require(headers.xTrailDeviceID, field: "asset.deviceId")
        let returnedRevision: String = try require(
            headers.xTrailFrameRevision,
            field: "asset.revision"
        )
        let returnedDigest: String = try require(headers.xTrailAssetSHA256, field: "asset.sha256")
        let returnedContentType = try require(
            headers.xTrailAssetContentType,
            field: "asset.contentType"
        )
        let returnedLength: Int = try require(headers.contentLength, field: "asset.contentLength")
        guard returnedDeviceID == deviceID,
              returnedRevision == revision,
              returnedDigest == expected.sha256,
              returnedContentType.rawValue == expected.contentType,
              returnedLength == expected.byteCount,
              returnedLength > 0,
              returnedLength <= maximumAssetBytes
        else {
            throw invalid("asset.headers")
        }

        let body: HTTPBody
        switch response.body {
        case let .png(value):
            guard expected.contentType == "image/png" else { throw invalid("asset.body.contentType") }
            body = value
        case let .jpeg(value):
            guard expected.contentType == "image/jpeg" else { throw invalid("asset.body.contentType") }
            body = value
        case let .imageWebp(value):
            guard expected.contentType == "image/webp" else { throw invalid("asset.body.contentType") }
            body = value
        case let .imageSvgXml(value):
            guard expected.contentType == "image/svg+xml" else { throw invalid("asset.body.contentType") }
            body = value
        case let .imageAvif(value):
            guard expected.contentType == "image/avif" else { throw invalid("asset.body.contentType") }
            body = value
        }
        let data: Data
        do {
            data = try await Data(collecting: body, upTo: expected.byteCount)
        } catch {
            throw invalid("asset.body")
        }
        guard data.count == expected.byteCount,
              ScreenshotWireMapper.sha256(data) == expected.sha256
        else {
            throw invalid("asset.integrity")
        }
        return data
    }

    private static func mapLayer(
        _ source: Components.Schemas.DeviceFrameLayerDescriptor,
        frameSize: ScreenPixelSize,
        totalByteCount: inout Int
    ) throws -> DeviceFrameWireDescriptor.Layer {
        guard let role = DeviceFrameLayerRole(rawValue: source.role.rawValue),
              let byteCount = Int(exactly: source.byteCount),
              byteCount > 0,
              byteCount <= maximumAssetBytes,
              isCanonicalDigest(source.sha256)
        else {
            throw invalid("descriptor.layer")
        }
        let maskPolarity = source.maskPolarity.flatMap {
            DeviceFrameMaskPolarity(rawValue: $0.rawValue)
        }
        guard (role == .displayMask) == (maskPolarity != nil) else {
            throw invalid("descriptor.layer.maskPolarity")
        }
        let pixelSize = try pixelSize(source.pixelSize, field: "descriptor.layer.pixelSize")
        let sourceRect = try rect(
            source.sourceRect,
            field: "descriptor.layer.sourceRect",
            requiresArea: true,
            maximumWidth: Double(pixelSize.width),
            maximumHeight: Double(pixelSize.height)
        )
        let destinationRect = try rect(
            source.destinationRect,
            field: "descriptor.layer.destinationRect",
            requiresArea: true,
            maximumWidth: Double(frameSize.width),
            maximumHeight: Double(frameSize.height)
        )
        let (newTotal, overflow) = totalByteCount.addingReportingOverflow(byteCount)
        guard !overflow, newTotal <= maximumTotalAssetBytes else {
            throw invalid("descriptor.layer.totalByteCount")
        }
        totalByteCount = newTotal
        return .init(
            role: role,
            maskPolarity: maskPolarity,
            pixelSize: pixelSize,
            sourceRect: sourceRect,
            destinationRect: destinationRect,
            contentType: source.contentType.rawValue,
            sha256: source.sha256,
            byteCount: byteCount
        )
    }

    private static func radii(
        _ source: Components.Schemas.DeviceFrameCornerRadii,
        displayRect: ScreenRect
    ) throws -> DeviceFrameCornerRadii {
        let values = [source.topLeft, source.topRight, source.bottomRight, source.bottomLeft]
        let maximum = min(displayRect.width, displayRect.height) / 2
        guard values.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= maximum }) else {
            throw invalid("descriptor.cornerRadii")
        }
        return DeviceFrameCornerRadii(
            topLeft: source.topLeft,
            topRight: source.topRight,
            bottomRight: source.bottomRight,
            bottomLeft: source.bottomLeft
        )
    }

    private static func artwork(
        _ source: Components.Schemas.DeviceFrameButtonArtwork,
        frameSize: ScreenPixelSize
    ) throws -> DeviceFrameButtonArtwork {
        func image(_ value: Components.Schemas.DeviceFrameInlineImage, field: String) throws -> DeviceFrameInlineImage {
            guard let png = Data(base64Encoded: value.png), !png.isEmpty else { throw invalid(field) }
            return DeviceFrameInlineImage(pixelSize: try pixelSize(value.pixelSize, field: field), png: png)
        }
        func frameRect(_ value: Components.Schemas.ScreenRect, field: String) throws -> ScreenRect {
            try rect(
                value,
                field: field,
                requiresArea: true,
                maximumWidth: Double(frameSize.width),
                maximumHeight: Double(frameSize.height)
            )
        }
        return DeviceFrameButtonArtwork(
            restRect: try frameRect(source.restRect, field: "descriptor.buttons.artwork.restRect"),
            revealedRect: try frameRect(source.revealedRect, field: "descriptor.buttons.artwork.revealedRect"),
            image: try image(source.image, field: "descriptor.buttons.artwork.image"),
            pressedImage: try source.pressedImage.map { try image($0, field: "descriptor.buttons.artwork.pressedImage") },
            well: try source.well.map {
                DeviceFrameButtonWell(
                    rect: try frameRect($0.rect, field: "descriptor.buttons.artwork.well.rect"),
                    image: try image($0.image, field: "descriptor.buttons.artwork.well.image")
                )
            }
        )
    }

    private static func pixelSize(
        _ source: Components.Schemas.ScreenPixelSize,
        field: String
    ) throws -> ScreenPixelSize {
        guard source.width > 0, source.height > 0 else { throw invalid(field) }
        return ScreenPixelSize(width: source.width, height: source.height)
    }

    private static func rect(
        _ source: Components.Schemas.ScreenRect,
        field: String,
        requiresArea: Bool,
        maximumWidth: Double,
        maximumHeight: Double
    ) throws -> ScreenRect {
        guard source.x.isFinite,
              source.y.isFinite,
              source.width.isFinite,
              source.height.isFinite,
              source.x >= 0,
              source.y >= 0,
              source.width >= 0,
              source.height >= 0,
              (!requiresArea || (source.width > 0 && source.height > 0)),
              source.x + source.width <= maximumWidth,
              source.y + source.height <= maximumHeight
        else {
            throw invalid(field)
        }
        return ScreenRect(x: source.x, y: source.y, width: source.width, height: source.height)
    }

    private static func isCanonicalIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isBoundedNonEmpty(_ value: String, maximumBytes: Int) -> Bool {
        isCanonicalIdentifier(value) && value.utf8.count <= maximumBytes
    }

    private static func isCanonicalDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    private static func require<Value>(_ value: Value?, field: String) throws -> Value {
        guard let value else { throw invalid(field) }
        return value
    }

    private static func invalid(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned an invalid device frame response.",
            details: [.init(key: "field", value: field)]
        )
    }
}
