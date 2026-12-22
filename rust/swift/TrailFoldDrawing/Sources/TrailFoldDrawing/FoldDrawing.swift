import Foundation
import Synchronization
import TrailMedia

/// How a drawing ended (`trail-fold-drawing/src/native.rs` reads these values).
enum FoldAnswer {
    /// Done; the bytes are the picture as PNG, or empty when the answer is only "yes".
    case done(Data)
    /// Nothing could be drawn.
    case nothing
    case noModel
    case cancelled
    case failed(String)

    var code: Int32 {
        switch self {
        case .done: 0
        case .nothing: 1
        case .noModel: 2
        case .cancelled: 3
        case .failed: 4
        }
    }

    var bytes: Data {
        switch self {
        case let .done(data): data
        case let .failed(message): Data(message.utf8)
        case .nothing, .noModel, .cancelled: Data()
        }
    }
}

public typealias FoldProgress = @convention(c) @Sendable (UInt, Double) -> Void
public typealias FoldCompletion = @convention(c) @Sendable (UInt, Int32, UnsafePointer<UInt8>?, Int) -> Void

/// The drawings under way, so that each can be cancelled by its number.
private final class FoldDrawings: Sendable {
    static let shared = FoldDrawings()

    private struct State {
        var next: UInt64 = 1
        var running: [UInt64: Task<Void, Never>] = [:]
    }

    private let state = Mutex(State())

    func start(_ work: @escaping @Sendable () async -> Void) -> UInt64 {
        state.withLock { state in
            let id = state.next
            state.next += 1
            // The task ends by taking this lock, so it is listed before it can leave.
            state.running[id] = Task { [self] in
                await work()
                _ = self.state.withLock { $0.running.removeValue(forKey: id) }
            }
            return id
        }
    }

    func cancel(_ id: UInt64) {
        state.withLock { $0.running[id] }?.cancel()
    }
}

/// The data folder whose downloaded Android art the models may use.
@_cdecl("trail_fold_register_data_directory")
public func trailFoldRegisterDataDirectory(_ path: UnsafePointer<CChar>) {
    AndroidFoldArt.register(dataDirectory: URL(fileURLWithPath: String(cString: path), isDirectory: true))
}

/// Starts one drawing and returns its number. `completion` runs exactly once, on any thread, and
/// `progress` never after it. The bytes passed in are copied; those passed out live for the call.
/// The process has to serve its main queue: RealityKit draws there.
@_cdecl("trail_fold_start")
public func trailFoldStart(
    _ request: UnsafePointer<UInt8>,
    _ requestLength: Int,
    _ picture: UnsafePointer<UInt8>?,
    _ pictureLength: Int,
    _ context: UInt,
    _ progress: FoldProgress,
    _ completion: FoldCompletion
) -> UInt64 {
    let request = Data(bytes: request, count: requestLength)
    let picture = picture.map { Data(bytes: $0, count: pictureLength) }
    return FoldDrawings.shared.start {
        let answer = await answer(request, picture: picture) { progress(context, $0) }
        answer.bytes.withUnsafeBytes { bytes in
            completion(context, answer.code, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }
}

@_cdecl("trail_fold_cancel")
public func trailFoldCancel(_ id: UInt64) {
    FoldDrawings.shared.cancel(id)
}

private func answer(
    _ request: Data,
    picture: Data?,
    progress: @escaping @Sendable (Double) -> Void
) async -> FoldAnswer {
    do {
        switch try JSONDecoder().decode(FoldRequest.self, from: request) {
        case let .canDraw(model):
            return await CaptureExporter.canDrawFold(model) ? .done(Data()) : .nothing
        case let .image(image):
            guard let screen = picture.flatMap(FoldPicture.decode) else { return .nothing }
            let drawn = await CaptureExporter.framedImage(
                image.scene(screen: screen), shell: nil, style: image.style.style
            )
            return drawn.flatMap(CaptureImageRenderer.png).map(FoldAnswer.done) ?? .nothing
        case let .preview(video):
            let drawn = await CaptureExporter.videoPreview(video.source, shell: nil)
            return drawn.flatMap(CaptureImageRenderer.png).map(FoldAnswer.done) ?? .nothing
        case let .export(video, style, codec, file):
            guard await CaptureExporter.canDrawFold(video.model) else { return .noModel }
            try await FoldVideoExporter.export(
                video: video.source, model: video.model, style: style.style, codec: codec, to: file, progress: progress
            )
            return .done(Data())
        }
    } catch is CancellationError {
        return .cancelled
    } catch CaptureExporter.Failure.noFoldModel {
        return .noModel
    } catch {
        return .failed(String(describing: error))
    }
}
