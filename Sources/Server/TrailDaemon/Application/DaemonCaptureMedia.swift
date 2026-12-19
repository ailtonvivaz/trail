import Foundation
import TrailRuntime

#if canImport(TrailMedia)
import AVFoundation
import CoreGraphics
import CoreText
import simd
import TrailMedia

/// Draws a Capture's preview and exports with TrailMedia, the code the desktop draws with.
enum DaemonCaptureMedia {
    private static let logger = TrailLogger(.daemon, "captures")

    static func measure(_ export: inout DaemonCaptureExport, video: DaemonCaptureManifest.Video, folder: URL) {
        export.sourceDurationNanoseconds = video.durationNanoseconds
        export.sourceByteCount = VideoBitRate.sourceBytes(video.mediaFiles.map { folder.appendingPathComponent($0) })
        do {
            let file = URL(fileURLWithPath: export.file.path)
            let allocation = try file.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
            export.allocatedByteCount = allocation.flatMap(UInt64.init(exactly:))
        } catch {
            logger.debug("Export allocation unavailable", ["capture": .id(export.captureID), "error.type": .type(of: error)])
        }
    }

    /// Draws the preview (the first picture as it will leave, full size) and its thumbnail into
    /// the package's `QuickLook/`; nil when it could not be drawn.
    @MainActor
    static func drawPreview(_ manifest: DaemonCaptureManifest, folder: URL) async -> DaemonCaptureManifest.Preview? {
        let shell = DaemonCaptureStore.frameArt(manifest, folder: folder).map(deviceShell)
        let image: CGImage?
        switch manifest.kind {
        case .image:
            guard let scene = imageScene(manifest, folder: folder) else { return nil }
            image = await CaptureExporter.framedImage(scene, shell: shell, style: CaptureExporter.previewStyle)
        case .video:
            guard let video = videoSource(manifest, folder: folder) else { return nil }
            image = await CaptureExporter.videoPreview(video, shell: shell)
        }
        guard let image, let png = CaptureImageRenderer.png(image) else {
            logger.debug("Capture preview not drawn", ["capture": .id(manifest.id)])
            return nil
        }
        // A video shows in Finder and Quick Look as a card: its first picture on white with ▶ and
        // its length. The clean picture (the poster) is what the app shows and copies.
        let card = manifest.kind == .video
            ? onWhite(image).flatMap { videoBadge($0, durationNanoseconds: manifest.video?.durationNanoseconds) }
            : nil
        let thumbnail = scaled(card ?? image, longSide: DaemonCaptureFormat.thumbnailLongSide).flatMap(CaptureImageRenderer.png)
        let still = manifest.kind == .video ? DaemonCaptureFormat.posterFile : DaemonCaptureFormat.previewFile
        do {
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent(still).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try png.write(to: folder.appendingPathComponent(still), options: .atomic)
            if let card, let cardPNG = CaptureImageRenderer.png(card) {
                try cardPNG.write(to: folder.appendingPathComponent(DaemonCaptureFormat.previewFile), options: .atomic)
            }
            if let thumbnail {
                try thumbnail.write(to: folder.appendingPathComponent(DaemonCaptureFormat.thumbnailFile), options: .atomic)
            }
            // A movie an earlier daemon made: Quick Look now shows the card.
            removeIfPresent(folder.appendingPathComponent("QuickLook/Preview.mp4"), manifest: manifest)
        } catch {
            logger.debug(
                "Capture preview not written",
                ["capture": .id(manifest.id), "error.type": .type(of: error)]
            )
            return nil
        }
        return .init(
            file: still,
            thumbnail: thumbnail == nil ? nil : DaemonCaptureFormat.thumbnailFile,
            look: foldModel(manifest) != nil ? "fold3D" : shell == nil ? "bare" : "framed2D",
            quickLook: card == nil ? nil : DaemonCaptureFormat.previewFile,
            revision: DaemonCaptureFormat.previewRevision
        )
    }

    private static func removeIfPresent(_ file: URL, manifest: DaemonCaptureManifest) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            logger.debug(
                "Stale preview file left",
                ["capture": .id(manifest.id), "file": .private(file.lastPathComponent), "error.type": .type(of: error)]
            )
        }
    }

    /// `image` over white, as Finder and Quick Look show a video's card.
    private static func onWhite(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            logger.debug("Video card context unavailable")
            return nil
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage()
    }

    /// `image` with a dark capsule in its lower left: a play triangle and the video's length.
    private static func videoBadge(_ image: CGImage, durationNanoseconds: UInt64?) -> CGImage? {
        let width = image.width
        let height = image.height
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            logger.debug("Video badge context unavailable")
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let unit = Double(max(width, height)) / 512
        let fontSize = 22 * unit
        let seconds = Int((durationNanoseconds ?? 0) / 1_000_000_000)
        let text = durationNanoseconds == nil ? nil : String(format: "%d:%02d", seconds / 60, seconds % 60)
        let line = text.map { text in
            CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                kCTFontAttributeName as NSAttributedString.Key: CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
                    ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil),
                kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 1, alpha: 1),
            ]))
        }
        let textWidth = line.map { Double(CTLineGetTypographicBounds($0, nil, nil, nil)) } ?? 0
        let triangle = 16 * unit
        let padding = 12 * unit
        let gap = line == nil ? 0 : 8 * unit
        let badge = CGRect(
            x: 16 * unit,
            y: 16 * unit,
            width: padding * 2 + triangle + gap + textWidth,
            height: 40 * unit
        )
        context.setFillColor(CGColor(gray: 0, alpha: 0.62))
        context.addPath(CGPath(roundedRect: badge, cornerWidth: badge.height / 2, cornerHeight: badge.height / 2, transform: nil))
        context.fillPath()

        let top = badge.midY + triangle / 2
        let left = badge.minX + padding
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.move(to: CGPoint(x: left, y: top))
        context.addLine(to: CGPoint(x: left + triangle * 0.9, y: badge.midY))
        context.addLine(to: CGPoint(x: left, y: top - triangle))
        context.closePath()
        context.fillPath()

        if let line {
            context.textPosition = CGPoint(x: left + triangle + gap, y: badge.midY - fontSize * 0.36)
            CTLineDraw(line, context)
        }
        return context.makeImage()
    }

    /// `image` shrunk so its longer side is at most `longSide`; as it is when already smaller.
    private static func scaled(_ image: CGImage, longSide: Int) -> CGImage? {
        let scale = min(1, Double(longSide) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            logger.debug("Thumbnail context unavailable")
            return nil
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// One destination and the same track guarantees with or without a frame.
    static func export(
        _ manifest: DaemonCaptureManifest,
        folder: URL,
        options: DaemonCaptureExportOptions,
        plan: VideoEditPlan? = nil,
        to file: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> DaemonCaptureExport {
        do {
            if manifest.kind == .video, !options.framed {
                guard let video = manifest.video else {
                    throw TrailError(code: .invalidArgument, message: "The video has no recorded frames to export.")
                }
                // What the screen reader said, drawn and as a subtitle track, when the export asks for it.
                let captions = options.captions ? video.captions ?? [] : []
                let export = try await DaemonVideoPlainExporter.export(
                    captureID: manifest.id,
                    video: video,
                    directory: folder,
                    codec: options.codec,
                    rotateByHeldOrientation: manifest.rotateByHeldOrientation,
                    captions: DaemonVideoCaptions.media(captions),
                    timing: options.timing(plan, recordedDuration: video.durationNanoseconds),
                    touchColor: options.touches ? options.touchColor : nil,
                    to: file,
                    progress: progress
                )
                return DaemonCaptureExport(
                    captureID: manifest.id,
                    kind: .video,
                    file: export.file,
                    width: export.width,
                    height: export.height,
                    byteCount: export.byteCount,
                    codec: export.codec,
                    durationNanoseconds: export.durationNanoseconds,
                    frames: export.frames,
                    captions: !captions.isEmpty,
                    edits: plan?.edits
                )
            }
            let shell = DaemonCaptureStore.frameArt(manifest, folder: folder).map(deviceShell)
            return try await draw(
                manifest, folder: folder, shell: shell, style: style(options), options: options, plan: plan, to: file,
                progress: progress
            )
        } catch VideoExportIssue.audio {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail couldn’t export the recorded audio. The original capture is unchanged.",
                details: [.init(key: "reason", value: "audio_unavailable")]
            )
        } catch VideoExportIssue.captions {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail couldn’t export the subtitles. The original capture is unchanged.",
                details: [.init(key: "reason", value: "captions_unavailable")]
            )
        } catch VideoExportIssue.stalled {
            throw TrailError(
                code: .timeout,
                message: "The video export stopped making progress. Try exporting again.",
                retryable: true,
                details: [.init(key: "reason", value: "media_writer_stalled")]
            )
        } catch CaptureExporter.Failure.noFoldModel {
            throw TrailError(
                code: .capabilityUnavailable,
                message: CaptureExporter.Failure.noFoldModel.errorDescription ?? "The 3D device is not available.",
                details: [.init(key: "reason", value: "fold_model_missing")]
            )
        } catch CaptureExporter.Failure.noFrame {
            throw TrailError(
                code: .capabilityUnavailable,
                message: CaptureExporter.Failure.noFrame.errorDescription ?? "The device's frame is not available.",
                details: [.init(key: "reason", value: "frame_missing")]
            )
        }
    }

    @MainActor
    private static func draw(
        _ manifest: DaemonCaptureManifest,
        folder: URL,
        shell: DeviceShell?,
        style: CaptureStyle,
        options: DaemonCaptureExportOptions,
        plan: VideoEditPlan? = nil,
        to file: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> DaemonCaptureExport {
        switch manifest.kind {
        case .image:
            guard let scene = imageScene(manifest, folder: folder) else {
                throw TrailError(code: .internal, message: "The image's screen could not be read.")
            }
            // Without the 3D model the foldable leaves as its preview: the pose already drawn.
            if options.framed, scene.foldPanel != nil, !(await CaptureExporter.canDrawFold(scene.foldModel)) {
                return try exportDrawnPreview(manifest, folder: folder, style: style, to: file)
            }
            let size = try await CaptureExporter.exportImage(scene, shell: shell, framed: options.framed, style: style, to: file)
            return DaemonCaptureExport(
                captureID: manifest.id,
                kind: .image,
                file: file,
                width: Int(size.width),
                height: Int(size.height),
                byteCount: byteCount(file),
                codec: nil,
                durationNanoseconds: nil,
                frames: nil
            )
        case .video:
            guard let video = videoSource(manifest, folder: folder, captions: options.captions) else {
                throw TrailError(code: .invalidArgument, message: "The video has no recorded frames to export.")
            }
            let codec: VideoCodec = options.codec == .h264 ? .h264 : .hevc
            let timing = options.timing(plan, recordedDuration: manifest.video?.durationNanoseconds)
            try await CaptureExporter.exportFramedVideo(
                video, shell: shell, style: style, codec: codec, timing: timing, to: file,
                progress: progress
            )
            let size = await videoSize(file)
            return DaemonCaptureExport(
                captureID: manifest.id,
                kind: .video,
                file: file,
                width: size.width,
                height: size.height,
                byteCount: byteCount(file),
                codec: options.codec,
                durationNanoseconds: plan?.outputDuration ?? manifest.video?.durationNanoseconds,
                frames: nil,
                captions: !video.captions.isEmpty,
                edits: plan?.edits
            )
        }
    }

    /// The preview a Mac with the model drew (`fold3D`), placed in the export's style.
    private static func exportDrawnPreview(
        _ manifest: DaemonCaptureManifest,
        folder: URL,
        style: CaptureStyle,
        to file: URL
    ) throws -> DaemonCaptureExport {
        guard let preview = manifest.preview, preview.look == "fold3D" else { throw CaptureExporter.Failure.noFoldModel }
        let data: Data
        do {
            data = try Data(contentsOf: folder.appendingPathComponent(preview.file))
        } catch {
            logger.debug("Drawn preview unreadable", ["capture": .id(manifest.id), "error.type": .type(of: error)])
            throw CaptureExporter.Failure.noFoldModel
        }
        guard let drawn = CaptureImageRenderer.image(png: data),
              let placed = CaptureImageRenderer.place(drawn, style: style),
              let png = CaptureImageRenderer.png(placed)
        else { throw CaptureExporter.Failure.notDrawn }
        try png.write(to: file, options: .atomic)
        return DaemonCaptureExport(
            captureID: manifest.id,
            kind: .image,
            file: file,
            width: placed.width,
            height: placed.height,
            byteCount: byteCount(file),
            codec: nil,
            durationNanoseconds: nil,
            frames: nil
        )
    }

    // MARK: Inputs

    private static func style(_ options: DaemonCaptureExportOptions) -> CaptureStyle {
        func rgb(_ color: DaemonCaptureExportOptions.Color) -> CaptureStyle.RGB {
            CaptureStyle.RGB(red: color.red, green: color.green, blue: color.blue)
        }
        let aspect: CaptureStyle.Aspect = switch options.aspect {
        case .square: .square
        case .portrait: .portrait
        case .fourByFive: .fourByFive
        case .landscape: .landscape
        }
        return CaptureStyle(
            background: options.background.map { .color(rgb($0)) } ?? .none,
            aspect: aspect,
            showsTouches: options.touches,
            touchColor: rgb(options.touchColor)
        )
    }

    private static func imageScene(_ manifest: DaemonCaptureManifest, folder: URL) -> CaptureImageScene? {
        guard let image = manifest.image, let geometry = manifest.screen else { return nil }
        let png: Data
        do {
            png = try Data(contentsOf: folder.appendingPathComponent(image.file))
        } catch {
            logger.debug("Image screen unreadable", ["capture": .id(manifest.id)])
            return nil
        }
        guard let screen = CaptureImageRenderer.image(png: png) else { return nil }
        let display = geometry.display
        let panel: FoldPanel? = manifest.device.foldable
            ? (display?.posture == .folded ? .cover : .inner)
            : nil
        return CaptureImageScene(
            screen: screen,
            contentRotation: display?.contentRotation ?? 0,
            holding: geometry.devicePhysicalOrientation?.rawValue,
            foldPanel: panel,
            hingeAngle: manifest.fold?.hingeAngleDegrees,
            view: manifest.view.flatMap(foldPose),
            foldModel: foldModel(manifest)
        )
    }

    /// The 3D model a foldable Capture is drawn on, by the hardware model it was taken on; nil
    /// for a single-panel device or a foldable without its own model.
    static func foldModel(_ manifest: DaemonCaptureManifest) -> FoldDeviceModel? {
        guard manifest.device.foldable else { return nil }
        return FoldDeviceModel(hardwareModel: manifest.device.hardwareModel)
    }

    private static func foldPose(_ view: DaemonCaptureView) -> FoldPose? {
        guard view.rotation.count == 4 else { return nil }
        let r = view.rotation.map(Float.init)
        return FoldPose(
            hingeAngle: view.hingeAngleDegrees,
            scene: simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3]),
            foldTurnShare: view.foldTurnShare
        )
    }

    /// `captions`: draw the screen reader's speech and carry it as a subtitle track (an export asked for it).
    static func videoSource(_ manifest: DaemonCaptureManifest, folder: URL, captions: Bool = false) -> VideoSource? {
        guard let video = manifest.video, !video.segments.isEmpty else { return nil }
        return videoSource(
            video, folder: folder, model: foldModel(manifest),
            captions: captions ? DaemonVideoCaptions.media(video.captions ?? []) : []
        )
    }

    static func videoSource(
        _ video: DaemonCaptureManifest.Video, folder: URL, model: FoldDeviceModel? = nil, captions: [VideoCaption]
    ) -> VideoSource {
        return VideoSource(
            folder: folder,
            segments: video.segments.map {
                .init(
                    file: $0.file,
                    panel: $0.panel,
                    startNanoseconds: $0.startNanoseconds,
                    width: $0.pixelSize.width,
                    height: $0.pixelSize.height
                )
            },
            timelineFile: video.timeline,
            durationMilliseconds: video.durationNanoseconds.map { Int($0 / 1_000_000) },
            foldModel: model,
            audio: audio(video.sound),
            captions: captions
        )
    }

    private static func audio(_ sound: ScreenVideoSound) -> VideoSource.Audio? {
        guard case let .recorded(track) = sound else { return nil }
        return .init(file: track.file, startNanoseconds: track.startNanoseconds)
    }

    private static func deviceShell(_ frame: DaemonCaptureFrameArt) -> DeviceShell {
        func rect(_ r: ScreenRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.width, height: r.height) }
        return DeviceShell(
            frameSize: CGSize(width: frame.frameSize.width, height: frame.frameSize.height),
            displayRect: rect(frame.displayRect),
            cornerRadii: [
                frame.cornerRadii.topLeft,
                frame.cornerRadii.topRight,
                frame.cornerRadii.bottomRight,
                frame.cornerRadii.bottomLeft,
            ].map { CGFloat($0) },
            quarterTurns: frame.contentRotation,
            layers: frame.layers.map { layer in
                let role: DeviceShell.Role = switch layer.role {
                case .shellUnderlay: .underlay
                case .shellOverlay: .overlay
                case .displayMask: .mask
                }
                return DeviceShell.Layer(
                    role: role,
                    maskShowsScreen: layer.maskPolarity != .occludedAlpha,
                    sourceRect: rect(layer.sourceRect),
                    destinationRect: rect(layer.destinationRect),
                    data: layer.png
                )
            }
        )
    }

    private static func byteCount(_ file: URL) -> UInt64 {
        do {
            return (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? 0
        } catch {
            logger.debug("Export size unreadable", ["file": .private(file.lastPathComponent)])
            return 0
        }
    }

    private static func videoSize(_ file: URL) async -> (width: Int, height: Int) {
        do {
            let asset = AVURLAsset(url: file)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return (0, 0) }
            let size = try await track.load(.naturalSize)
            return (Int(size.width), Int(size.height))
        } catch {
            logger.debug("Export video size unreadable", ["file": .private(file.lastPathComponent)])
            return (0, 0)
        }
    }
}

#endif
