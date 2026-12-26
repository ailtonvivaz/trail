import CoreGraphics
import Foundation
import ImageIO
import simd
import TrailMedia
import TrailVideoTiming

/// One drawing, as the daemon asks for it.
enum FoldRequest: Decodable {
    case canDraw(FoldDeviceModel)
    case image(Image)
    case preview(Video)
    case export(Video, Style, VideoCodec, URL)

    struct Image: Decodable {
        let contentRotation: Int
        let holding: String?
        let foldPanel: FoldPanel?
        let hingeAngle: Double?
        let view: Pose?
        let model: FoldDeviceModel
        let style: Style

        func scene(screen: CGImage) -> CaptureImageScene {
            CaptureImageScene(
                screen: screen,
                contentRotation: contentRotation,
                holding: holding,
                foldPanel: foldPanel,
                hingeAngle: hingeAngle,
                view: view?.pose,
                foldModel: model
            )
        }
    }

    struct Pose: Decodable {
        let hingeAngle: Double
        /// A quaternion, x, y, z, w.
        let rotation: [Float]
        let foldTurnShare: Double

        var pose: FoldPose? {
            guard rotation.count == 4 else { return nil }
            return FoldPose(
                hingeAngle: hingeAngle,
                scene: simd_quatf(ix: rotation[0], iy: rotation[1], iz: rotation[2], r: rotation[3]),
                foldTurnShare: foldTurnShare
            )
        }
    }

    struct Color: Decodable {
        let red: Double
        let green: Double
        let blue: Double

        var rgb: CaptureStyle.RGB { .init(red: red, green: green, blue: blue) }
    }

    /// What is absent keeps the drawing code's own value.
    struct Style: Decodable {
        let background: Color?
        let aspect: String?
        let padding: Double?
        let showsTouches: Bool
        let touchColor: Color?

        var style: CaptureStyle {
            var style = CaptureStyle(showsTouches: showsTouches)
            style.background = background.map { .color($0.rgb) } ?? .none
            if let aspect = aspect.flatMap(CaptureStyle.Aspect.init) { style.aspect = aspect }
            if let padding { style.padding = padding }
            if let touchColor { style.touchColor = touchColor.rgb }
            return style
        }
    }

    struct Video: Decodable {
        struct Segment: Decodable {
            let file: String
            let panel: String
            let startMilliseconds: Int
            let width: Int
            let height: Int
        }

        struct Audio: Decodable {
            let file: String
            let startMilliseconds: Int
        }

        struct Caption: Decodable {
            let text: String
            let start: UInt64
            let end: UInt64
            let wholeEnd: UInt64?
        }

        struct TimeMap: Decodable {
            struct Section: Decodable {
                let start: UInt64
                let end: UInt64
            }

            let duration: UInt64
            let sections: [Section]
            let accelerated: Bool
        }

        let folder: String
        let segments: [Segment]
        let timelineFile: String
        let durationMilliseconds: Int?
        let model: FoldDeviceModel
        let audio: Audio?
        let captions: [Caption]
        let timeMap: TimeMap?

        var source: VideoSource {
            VideoSource(
                folder: URL(fileURLWithPath: folder, isDirectory: true),
                segments: segments.map {
                    .init(
                        file: $0.file,
                        panel: $0.panel,
                        startMilliseconds: $0.startMilliseconds,
                        width: $0.width,
                        height: $0.height
                    )
                },
                timelineFile: timelineFile,
                durationMilliseconds: durationMilliseconds,
                foldModel: model,
                audio: audio.map { .init(file: $0.file, startMilliseconds: $0.startMilliseconds) },
                captions: captions.map {
                    VideoCaption(
                        text: $0.text,
                        start: Double($0.start) / 1e9,
                        end: Double($0.end) / 1e9,
                        wholeEnd: $0.wholeEnd.map { Double($0) / 1e9 }
                    )
                },
                timeMap: timeMap.map { map in
                    VideoTimeMap(
                        duration: map.duration,
                        sections: map.sections.filter { $0.start <= $0.end }.map { $0.start ..< $0.end },
                        accelerated: map.accelerated
                    )
                }
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case operation, model, image, video, style, codec, file
    }

    private enum Operation: String, Decodable {
        case canDraw, image, preview, export
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Operation.self, forKey: .operation) {
        case .canDraw:
            self = .canDraw(try container.decode(FoldDeviceModel.self, forKey: .model))
        case .image:
            self = .image(try container.decode(Image.self, forKey: .image))
        case .preview:
            self = .preview(try container.decode(Video.self, forKey: .video))
        case .export:
            self = .export(
                try container.decode(Video.self, forKey: .video),
                try container.decode(Style.self, forKey: .style),
                try container.decode(VideoCodec.self, forKey: .codec),
                URL(fileURLWithPath: try container.decode(String.self, forKey: .file))
            )
        }
    }
}

enum FoldPicture {
    static func decode(_ png: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
