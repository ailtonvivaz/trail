#if os(Linux)
    import CTrailFFmpeg
    import Foundation
    import Synchronization
    import TrailLogging
    import TrailRuntime

    /// H.264 on Linux through FFmpeg's libavcodec, loaded at run time (`CTrailFFmpeg`): VA-API on the
    /// host GPU first, libx264 on the CPU when VA-API cannot open. Both use the Main profile without
    /// B-frames, so every frame comes out in the call that sent it and the `avcC` record needs no
    /// High-profile extension. Measured (Intel HD 4400, 720×1600): VA-API ~41 fps at 69% of
    /// a core, libx264 `veryfast`/`zerolatency` ~51 fps at 157%.
    package struct LibavcodecH264CompressionSessionFactory: H264CompressionSessionFactory {
        package init() {}

        package func makeSession(
            width: Int,
            height: Int,
            configuration: H264EncoderConfiguration,
            mediaQueue: DispatchQueue,
            metricsRecorder: ScreenStreamProducerMetricsRecorder,
            clock: any RuntimeClock
        ) throws -> any H264CompressionSession {
            try LibavcodecH264CompressionSession(
                width: width,
                height: height,
                configuration: configuration,
                mediaQueue: mediaQueue,
                metricsRecorder: metricsRecorder,
                clock: clock
            )
        }
    }

    /// The host's H.264 encoder: libavcodec on Linux.
    package func makeHostH264CompressionSessionFactory() -> any H264CompressionSessionFactory {
        LibavcodecH264CompressionSessionFactory()
    }

    /// FFmpeg's functions, loaded once per process. The table is read-only after loading.
    struct FFmpegLibrary: @unchecked Sendable {
        let api: TrailFFmpegAPI

        static let shared: Result<FFmpegLibrary, TrailError> = {
            var reason = [CChar](repeating: 0, count: 512)
            guard let loaded = trail_ffmpeg_load(&reason, reason.count) else {
                let text = String(decoding: reason.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                H264EncodingLog.runtime.notice("FFmpeg unavailable; no H.264 on this host", [
                    "reason": .private(text),
                ])
                return .failure(TrailError(
                    code: .capabilityUnavailable,
                    message: "The mirror on Linux needs FFmpeg's libavcodec 60 (package libavcodec60 on Ubuntu and Debian).",
                    details: [
                        .init(key: "capability", value: "screenStream"),
                        .init(key: "reason", value: text),
                    ]
                ))
            }
            let api = loaded.pointee
            api.av_log_set_level(16) // AV_LOG_ERROR: FFmpeg's own chatter stays off stderr.
            return .success(FFmpegLibrary(api: api))
        }()

        func describe(_ code: Int32) -> String {
            var buffer = [CChar](repeating: 0, count: 256)
            _ = api.av_strerror(code, &buffer, buffer.count)
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    private final class LibavcodecH264CompressionSession: H264CompressionSession, Sendable {
        private let mediaQueue: DispatchQueue
        private let metricsRecorder: ScreenStreamProducerMetricsRecorder
        private let clock: any RuntimeClock
        /// Nil once invalidated. The encoder itself is touched only on `mediaQueue`.
        private let encoder: Mutex<LibavcodecH264Encoder?>

        init(
            width: Int,
            height: Int,
            configuration: H264EncoderConfiguration,
            mediaQueue: DispatchQueue,
            metricsRecorder: ScreenStreamProducerMetricsRecorder,
            clock: any RuntimeClock
        ) throws {
            let library = try FFmpegLibrary.shared.get()
            self.mediaQueue = mediaQueue
            self.metricsRecorder = metricsRecorder
            self.clock = clock
            encoder = Mutex(try LibavcodecH264Encoder.open(
                library: library,
                width: width,
                height: height,
                configuration: configuration
            ))
        }

        deinit {
            invalidate()
        }

        func encode(
            pixelBuffer: H264EncoderFrame,
            presentationTime: H264PresentationTime,
            epochRawValue: UInt64,
            forceKeyframe: Bool,
            completion: @escaping @Sendable (Result<H264CompressionOutcome, TrailError>) -> Void
        ) {
            guard let encoder = encoder.withLock({ $0 }) else {
                mediaQueue.async {
                    completion(.failure(TrailError(code: .cancelled, message: "The H.264 encoder is closed.")))
                }
                return
            }
            let metricsRecorder = metricsRecorder
            let clock = clock
            mediaQueue.async {
                let started = clock.now()
                let result = encoder.encode(
                    pixelBuffer,
                    presentationTime: presentationTime,
                    forceKeyframe: forceKeyframe
                )
                metricsRecorder.recordEncode(
                    epochRawValue: epochRawValue,
                    durationNanoseconds: ScreenStreamSaturating.elapsed(from: started, to: clock.now())
                )
                if case let .success(.encoded(output)) = result {
                    metricsRecorder.recordEncodedPayloadMaterialization(
                        epochRawValue: epochRawValue,
                        byteCount: output.payload.count
                    )
                }
                completion(result)
            }
        }

        func invalidate() {
            guard let encoder = encoder.withLock({ state -> LibavcodecH264Encoder? in
                defer { state = nil }
                return state
            }) else { return }
            // Frames already queued finish first; the encoder closes after them.
            mediaQueue.async { encoder.close() }
        }
    }

    /// One libavcodec H.264 encoder and its conversion state. Confined to the session's media queue
    /// (`@unchecked Sendable` only so the queue can carry it).
    private final class LibavcodecH264Encoder: @unchecked Sendable {
        enum Backend: String {
            case vaapi = "h264_vaapi"
            case libx264
        }

        private let api: TrailFFmpegAPI
        private let library: FFmpegLibrary
        private let backend: Backend
        private let width: Int
        private let height: Int
        private var context: UnsafeMutablePointer<AVCodecContext>?
        /// VA-API surfaces the hardware frames come from; nil on libx264.
        private var hardwareFrames: UnsafeMutablePointer<AVBufferRef>?
        /// The CPU picture the source is converted into (NV12 for VA-API, YUV 4:2:0 for libx264).
        private var picture: UnsafeMutablePointer<AVFrame>?
        private var packet: UnsafeMutablePointer<AVPacket>?
        private var scaler: OpaquePointer?
        private var scalerSource: H264EncoderFrame.PixelFormat?
        /// Parameter sets from the last access unit that carried them, for an IDR that does not.
        private var sequenceParameterSets: [Data] = []
        private var pictureParameterSets: [Data] = []
        private var closed = false

        private init(library: FFmpegLibrary, backend: Backend, width: Int, height: Int) {
            self.library = library
            api = library.api
            self.backend = backend
            self.width = width
            self.height = height
        }

        deinit {
            close()
        }

        static func open(
            library: FFmpegLibrary,
            width: Int,
            height: Int,
            configuration: H264EncoderConfiguration
        ) throws -> LibavcodecH264Encoder {
            guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "H.264 4:2:0 needs an even frame size.",
                    details: [.init(key: "size", value: "\(width)x\(height)")]
                )
            }
            var failures: [String] = []
            for backend in [Backend.vaapi, .libx264] {
                let encoder = LibavcodecH264Encoder(library: library, backend: backend, width: width, height: height)
                do {
                    try encoder.start(configuration: configuration)
                    H264EncodingLog.runtime.notice("H.264 encoder opened", [
                        "backend": .public(backend == .vaapi ? "vaapi" : "libx264"),
                        "size": .private("\(width)x\(height)"),
                    ])
                    return encoder
                } catch {
                    encoder.close()
                    H264EncodingLog.runtime.debug(
                        "H.264 encoder \(backend.rawValue, privacy: .private) could not open: \(error: error)"
                    )
                    failures.append("\(backend.rawValue): \((error as? TrailError)?.message ?? String(describing: error))")
                }
            }
            throw TrailError(
                code: .capabilityUnavailable,
                message: "No H.264 encoder could open on this host (VA-API or libx264).",
                details: [
                    .init(key: "capability", value: "screenStream"),
                    .init(key: "reason", value: failures.joined(separator: "; ")),
                ]
            )
        }

        private func start(configuration: H264EncoderConfiguration) throws {
            guard let codec = api.avcodec_find_encoder_by_name(backend.rawValue) else {
                throw failure("FFmpeg has no \(backend.rawValue) encoder.")
            }
            guard let context = api.avcodec_alloc_context3(codec) else {
                throw failure("The H.264 encoder context could not be allocated.")
            }
            self.context = context
            context.pointee.width = Int32(width)
            context.pointee.height = Int32(height)
            context.pointee.time_base = AVRational(num: 1, den: Int32(configuration.targetFrameRate))
            context.pointee.framerate = AVRational(num: Int32(configuration.targetFrameRate), den: 1)
            context.pointee.bit_rate = Int64(configuration.averageBitRate)
            context.pointee.gop_size = Int32(clamping: configuration.maximumKeyFrameInterval)
            context.pointee.max_b_frames = 0
            context.pointee.profile = 77 // FF_PROFILE_H264_MAIN: no High-profile avcC extension.

            var options: OpaquePointer?
            defer { api.av_dict_free(&options) }
            let pictureFormat: AVPixelFormat
            switch backend {
            case .vaapi:
                try openHardwareFrames()
                context.pointee.pix_fmt = AV_PIX_FMT_VAAPI
                context.pointee.hw_frames_ctx = api.av_buffer_ref(hardwareFrames)
                pictureFormat = AV_PIX_FMT_NV12
                // One frame in flight: the packet comes back in the call that sent the frame.
                _ = api.av_dict_set(&options, "async_depth", "1", 0)
            case .libx264:
                context.pointee.pix_fmt = AV_PIX_FMT_YUV420P
                pictureFormat = AV_PIX_FMT_YUV420P
                _ = api.av_dict_set(&options, "preset", "veryfast", 0)
                _ = api.av_dict_set(&options, "tune", "zerolatency", 0)
                // A requested keyframe is an IDR a new decoder can start from.
                _ = api.av_dict_set(&options, "forced-idr", "1", 0)
            }
            try check(api.avcodec_open2(context, nil, &options), "open the encoder")

            guard let picture = api.av_frame_alloc(), let packet = api.av_packet_alloc() else {
                throw failure("The H.264 encoder frames could not be allocated.")
            }
            self.picture = picture
            self.packet = packet
            picture.pointee.format = pictureFormat.rawValue
            picture.pointee.width = Int32(width)
            picture.pointee.height = Int32(height)
            try check(api.av_frame_get_buffer(picture, 0), "allocate the picture")
        }

        private func openHardwareFrames() throws {
            var device: UnsafeMutablePointer<AVBufferRef>?
            try check(api.av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VAAPI, nil, nil, 0), "open VA-API")
            defer { api.av_buffer_unref(&device) }
            guard let frames = api.av_hwframe_ctx_alloc(device) else {
                throw failure("The VA-API frame pool could not be allocated.")
            }
            hardwareFrames = frames
            guard let poolBytes = frames.pointee.data else {
                throw failure("The VA-API frame pool has no context.")
            }
            let pool = UnsafeMutableRawPointer(poolBytes).assumingMemoryBound(to: AVHWFramesContext.self)
            pool.pointee.format = AV_PIX_FMT_VAAPI
            pool.pointee.sw_format = AV_PIX_FMT_NV12
            pool.pointee.width = Int32(width)
            pool.pointee.height = Int32(height)
            pool.pointee.initial_pool_size = 8
            try check(api.av_hwframe_ctx_init(frames), "create the VA-API frame pool")
        }

        func encode(
            _ frame: H264EncoderFrame,
            presentationTime: H264PresentationTime,
            forceKeyframe: Bool
        ) -> Result<H264CompressionOutcome, TrailError> {
            guard !closed, let context, let picture, let packet else {
                return .failure(TrailError(code: .cancelled, message: "The H.264 encoder is closed."))
            }
            guard frame.width == width, frame.height == height else {
                return .failure(TrailError(
                    code: .invalidArgument,
                    message: "The frame size differs from the H.264 session's.",
                    details: [.init(key: "frame", value: "\(frame.width)x\(frame.height)")]
                ))
            }
            do {
                try check(api.av_frame_make_writable(picture), "reuse the picture")
                try convert(frame, into: picture)
                var input = picture
                var hardware: UnsafeMutablePointer<AVFrame>?
                defer { if hardware != nil { api.av_frame_free(&hardware) } }
                if let hardwareFrames {
                    guard let uploaded = api.av_frame_alloc() else {
                        throw failure("The VA-API frame could not be allocated.")
                    }
                    hardware = uploaded
                    try check(api.av_hwframe_get_buffer(hardwareFrames, uploaded, 0), "take a VA-API surface")
                    try check(api.av_hwframe_transfer_data(uploaded, picture, 0), "upload to VA-API")
                    input = uploaded
                }
                input.pointee.pts = presentationTime.value
                input.pointee.pict_type = forceKeyframe ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE
                try check(api.avcodec_send_frame(context, input), "send the frame")

                var bytes = Data()
                var keyFlag = false
                while true {
                    let status = api.avcodec_receive_packet(context, packet)
                    if status == TRAIL_AVERROR_EAGAIN || status == TRAIL_AVERROR_EOF { break }
                    try check(status, "receive the packet")
                    if let data = packet.pointee.data, packet.pointee.size > 0 {
                        bytes.append(data, count: Int(packet.pointee.size))
                    }
                    keyFlag = keyFlag || (packet.pointee.flags & 1) != 0 // AV_PKT_FLAG_KEY
                    api.av_packet_unref(packet)
                }
                guard !bytes.isEmpty else {
                    H264EncodingLog.runtime.debug("H.264 encoder returned no packet for a frame; counted as dropped")
                    return .success(.dropped)
                }
                return output(from: bytes, keyFlag: keyFlag)
            } catch let error as TrailError {
                return .failure(error)
            } catch {
                return .failure(failure("The H.264 frame could not be encoded: \(error)"))
            }
        }

        private func output(from bytes: Data, keyFlag: Bool) -> Result<H264CompressionOutcome, TrailError> {
            let unit = H264AnnexB.accessUnit(from: bytes)
            if !unit.sequenceParameterSets.isEmpty { sequenceParameterSets = unit.sequenceParameterSets }
            if !unit.pictureParameterSets.isEmpty { pictureParameterSets = unit.pictureParameterSets }
            guard !unit.payload.isEmpty, unit.payload.count <= ScreenStreamLimits.maximumPayloadBytes else {
                return .failure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "The H.264 encoder returned an empty or oversized access unit.",
                    details: [.init(key: "bytes", value: String(unit.payload.count))]
                ))
            }
            let isKeyframe = unit.containsIDR || (keyFlag && !unit.sequenceParameterSets.isEmpty)
            var configuration: Data?
            if isKeyframe {
                do {
                    configuration = try H264AVCCBuilder.decoderConfiguration(
                        parameterSets: sequenceParameterSets + pictureParameterSets,
                        nalUnitHeaderLength: H264AnnexB.avccLengthSize
                    )
                } catch let error as TrailError {
                    return .failure(error)
                } catch {
                    return .failure(failure("The H.264 avcC decoder configuration could not be built."))
                }
            }
            return .success(.encoded(H264CompressionOutput(
                isKeyframe: isKeyframe,
                decoderConfiguration: configuration,
                payload: unit.payload
            )))
        }

        /// One swscale pass from the source layout to the encoder's YUV picture.
        private func convert(_ frame: H264EncoderFrame, into picture: UnsafeMutablePointer<AVFrame>) throws {
            let sourceFormat: AVPixelFormat = switch frame.format {
            case .rgb24: AV_PIX_FMT_RGB24
            case .rgba: AV_PIX_FMT_RGBA
            case .bgra: AV_PIX_FMT_BGRA
            }
            if scaler == nil || scalerSource != frame.format {
                scaler = api.sws_getCachedContext(
                    scaler,
                    Int32(width), Int32(height), sourceFormat,
                    Int32(width), Int32(height), AVPixelFormat(rawValue: picture.pointee.format),
                    2, // SWS_BILINEAR (no scaling happens; the flag picks the chroma filter)
                    nil, nil, nil
                )
                scalerSource = frame.format
            }
            guard let scaler else { throw failure("The colour converter could not be created.") }
            let destination = [picture.pointee.data.0, picture.pointee.data.1, picture.pointee.data.2]
            let destinationStrides = [picture.pointee.linesize.0, picture.pointee.linesize.1, picture.pointee.linesize.2]
            let rows = frame.pixels.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                let sources: [UnsafePointer<UInt8>?] = [base]
                let sourceStrides: [Int32] = [Int32(frame.bytesPerRow)]
                return api.sws_scale(scaler, sources, sourceStrides, 0, Int32(height), destination, destinationStrides)
            }
            guard rows == Int32(height) else {
                throw failure("The colour conversion wrote \(rows) of \(height) rows.")
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            if let scaler { api.sws_freeContext(scaler) }
            scaler = nil
            if picture != nil { api.av_frame_free(&picture) }
            if packet != nil { api.av_packet_free(&packet) }
            if context != nil { api.avcodec_free_context(&context) }
            if hardwareFrames != nil { api.av_buffer_unref(&hardwareFrames) }
        }

        private func check(_ status: Int32, _ step: String) throws {
            guard status < 0 else { return }
            throw failure("libavcodec could not \(step): \(library.describe(status)) (\(status)).")
        }

        private func failure(_ message: String) -> TrailError {
            TrailError(
                code: .hostTransportUnavailable,
                message: message,
                retryable: true,
                details: [.init(key: "encoder", value: backend.rawValue)]
            )
        }
    }
#endif
