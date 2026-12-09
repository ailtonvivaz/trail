import CoreGraphics
import ImageIO
import SwiftUI

struct DeviceFrameLayerImage: View {
    let layer: MirrorDeviceFrameLayer

    var body: some View {
        if let image = DeviceFrameImageCache.image(for: layer) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
        }
    }
}

@MainActor
private enum DeviceFrameImageCache {
    private static let images: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 128 * 1_024 * 1_024
        return cache
    }()

    static func image(for layer: MirrorDeviceFrameLayer) -> CGImage? {
        let rect = layer.sourceRect
        let key = "\(layer.sha256):\(rect.minX),\(rect.minY),\(rect.width),\(rect.height)" as NSString
        if let cached = images.object(forKey: key) {
            return cached
        }
        guard let source = CGImageSourceCreateWithData(layer.data as CFData, nil),
              let original = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }

        let fullRect = CGRect(
            x: 0,
            y: 0,
            width: original.width,
            height: original.height
        )
        let requested = layer.sourceRect.integral.intersection(fullRect)
        guard !requested.isEmpty,
              let image = requested == fullRect ? original : original.cropping(to: requested)
        else { return nil }
        images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

struct DeviceDisplayMaskView: View {
    let frame: MirrorDeviceFrame
    let layout: DeviceMirrorLayout

    var body: some View {
        ZStack(alignment: .topLeading) {
            let visibleMasks = frame.masks.filter { $0.maskPolarity == .visibleAlpha }
            if visibleMasks.isEmpty {
                Rectangle().fill(.white)
            } else {
                ForEach(visibleMasks) { layer in
                    maskLayer(layer)
                }
            }

            ForEach(frame.masks.filter { $0.maskPolarity == .occludedAlpha }) { layer in
                maskLayer(layer)
                    .blendMode(.destinationOut)
            }
        }
        .frame(width: layout.displayRect.width, height: layout.displayRect.height)
        .compositingGroup()
    }

    private func maskLayer(_ layer: MirrorDeviceFrameLayer) -> some View {
        let rect = layout.displayLocalRect(forFrameRect: layer.destinationRect)
        return DeviceFrameLayerImage(layer: layer)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
    }
}
