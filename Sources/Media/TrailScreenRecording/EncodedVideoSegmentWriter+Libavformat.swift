#if os(Linux)
    import CTrailFFmpeg
    import Foundation
    import TrailRuntime

    /// libavformat's MP4 muxer, loaded once per process (`CTrailFFmpeg`). Read-only after loading.
    struct FFmpegMuxerLibrary: @unchecked Sendable {
        let api: TrailFFmpegMuxerAPI

        static let shared: Result<FFmpegMuxerLibrary, TrailError> = {
            var reason = [CChar](repeating: 0, count: 512)
            guard let loaded = trail_ffmpeg_load_muxer(&reason, reason.count) else {
                let text = String(decoding: reason.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                MediaLog.recording.notice("FFmpeg unavailable; no screen video on this host", [
                    "reason": .private(text),
                ])
                return .failure(TrailError(
                    code: .capabilityUnavailable,
                    message: "Screen video on Linux needs FFmpeg's libavformat 60 (package libavformat60 on Ubuntu and Debian).",
                    details: [
                        .init(key: "capability", value: "screenVideo"),
                        .init(key: "reason", value: text),
                    ]
                ))
            }
            let api = loaded.pointee
            api.av_log_set_level(16) // AV_LOG_ERROR: FFmpeg's own chatter stays off stderr.
            return .success(FFmpegMuxerLibrary(api: api))
        }()

        func describe(_ code: Int32) -> String {
            var buffer = [CChar](repeating: 0, count: 256)
            _ = api.av_strerror(code, &buffer, buffer.count)
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    /// Linux's segment writer: libavformat's MP4 muxer, passthrough (the access units and the
    /// `avcC`/`hvcC` record go in as they came), fragmented a second at a time like the Mac's, so a
    /// crash keeps what was recorded. The picture size comes from the stream's geometry: Android's
    /// encoders do not pad, so the coded and the visible picture match.
    ///
    /// Confined to its owning track; never accessed concurrently.
    final class EncodedVideoSegmentWriter {
        /// The muxer's clock before `avformat_write_header`, which may pick another; packets are
        /// rescaled to whatever the stream holds afterwards.
        private static let requestedTimeBase = AVRational(num: 1, den: 90_000)
        private static let nanosecondTimeBase = AVRational(num: 1, den: 1_000_000_000)
        private static let fragmentDurationMicroseconds = "1000000"

        let visibleSize: ScreenPixelSize
        private let library: FFmpegMuxerLibrary
        private let url: URL
        // Defaults keep every stored property set before the first step that can throw after the
        // context exists, so `deinit` runs and frees it.
        private var context: UnsafeMutablePointer<AVFormatContext>?
        private var packet: UnsafeMutablePointer<AVPacket>?
        private var timeBase = EncodedVideoSegmentWriter.requestedTimeBase
        private var lastDecodeTime: Int64?

        init(url: URL, codec: ScreenStreamCodec, configurationData: Data, visibleSize: ScreenPixelSize?) throws {
            guard let visibleSize else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The screen stream gave no picture size; the video file needs one."
                )
            }
            let library = try FFmpegMuxerLibrary.shared.get()
            let api = library.api
            self.library = library
            self.url = url
            self.visibleSize = visibleSize

            var context: UnsafeMutablePointer<AVFormatContext>?
            var status = api.avformat_alloc_output_context2(&context, nil, "mp4", url.path)
            guard status >= 0, let context else {
                throw Self.failure(library, status, "open an MP4 muxer")
            }
            // From here on `deinit` frees whatever was set up if a later step throws.
            self.context = context
            let stream = try Self.addStream(
                to: context,
                library: library,
                codec: codec,
                configurationData: configurationData,
                visibleSize: visibleSize
            )

            status = api.avio_open(&context.pointee.pb, url.path, AVIO_FLAG_WRITE)
            guard status >= 0 else { throw Self.failure(library, status, "create the video segment file") }

            var options: OpaquePointer?
            defer { api.av_dict_free(&options) }
            // `delay_moov`: the header waits for the first sample, so a segment that starts later in the
            // video keeps its start instead of being moved to zero.
            _ = api.av_dict_set(&options, "movflags", "empty_moov+default_base_moof+delay_moov", 0)
            _ = api.av_dict_set(&options, "frag_duration", Self.fragmentDurationMicroseconds, 0)
            status = api.avformat_write_header(context, &options)
            guard status >= 0 else { throw Self.failure(library, status, "write the video segment header") }
            // The muxer may have picked its own clock for the stream.
            timeBase = stream.pointee.time_base

            guard let packet = api.av_packet_alloc() else {
                throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not allocate a video packet.")
            }
            self.packet = packet
        }

        deinit {
            close(writingTrailer: false)
            if packet != nil { library.api.av_packet_free(&packet) }
        }

        func write(_ sample: EncodedVideoSample) -> EncodedVideoSampleWrite {
            let api = library.api
            guard let context, let packet else {
                return .failed(TrailError(code: .hostTransportUnavailable, message: "The video segment is already closed."))
            }
            guard let size = Int32(exactly: sample.payload.count) else {
                MediaLog.recording.debug("Skipped an access unit too large for an FFmpeg packet; bytes=\(sample.payload.count, privacy: .public)")
                return .skipped
            }
            var status = api.av_new_packet(packet, size)
            guard status >= 0 else {
                MediaLog.recording.debug("FFmpeg could not allocate a video packet; cause=\(library.describe(status), privacy: .private)")
                return .skipped
            }
            defer { api.av_packet_unref(packet) }
            sample.payload.withUnsafeBytes { bytes in
                guard let source = bytes.baseAddress else { return }
                packet.pointee.data.update(from: source.assumingMemoryBound(to: UInt8.self), count: bytes.count)
            }
            let presentation = rescale(sample.presentationNanoseconds)
            if let lastDecodeTime, presentation <= lastDecodeTime {
                // Two samples closer than one tick of the muxer's clock: MP4 needs a later time.
                return .skipped
            }
            packet.pointee.pts = presentation
            // No B-frames on these streams: decode order is presentation order.
            packet.pointee.dts = presentation
            packet.pointee.duration = max(1, rescale(sample.durationNanoseconds))
            packet.pointee.stream_index = 0
            packet.pointee.flags = sample.isKeyframe ? AV_PKT_FLAG_KEY : 0

            status = api.av_write_frame(context, packet)
            guard status >= 0 else {
                return .failed(Self.failure(library, status, "write a video sample"))
            }
            lastDecodeTime = presentation
            return .written
        }

        /// Writes the trailer and closes the file after at least one written sample. The last
        /// sample's duration already reaches `endNanoseconds`, so the file ends there.
        nonisolated(nonsending) func finish(endNanoseconds _: UInt64) async -> TrailError? {
            close(writingTrailer: true)
        }

        /// Abandons a segment that never got a sample; the track removes the file.
        func cancel() {
            close(writingTrailer: false)
        }

        @discardableResult
        private func close(writingTrailer: Bool) -> TrailError? {
            guard let context else { return nil }
            let api = library.api
            var error: TrailError?
            if writingTrailer {
                let status = api.av_write_trailer(context)
                if status < 0 { error = Self.failure(library, status, "finish the video segment") }
            }
            if context.pointee.pb != nil {
                let status = api.avio_closep(&context.pointee.pb)
                if status < 0, error == nil { error = Self.failure(library, status, "close the video segment file") }
            }
            api.avformat_free_context(context)
            self.context = nil
            return error
        }

        private func rescale(_ nanoseconds: UInt64) -> Int64 {
            library.api.av_rescale_q(Int64(min(nanoseconds, UInt64(Int64.max))), Self.nanosecondTimeBase, timeBase)
        }

        /// Adds the one video stream, with its record as extradata.
        private static func addStream(
            to context: UnsafeMutablePointer<AVFormatContext>,
            library: FFmpegMuxerLibrary,
            codec: ScreenStreamCodec,
            configurationData: Data,
            visibleSize: ScreenPixelSize
        ) throws -> UnsafeMutablePointer<AVStream> {
            let api = library.api
            guard let stream = api.avformat_new_stream(context, nil), let parameters = stream.pointee.codecpar else {
                throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not add the video stream.")
            }
            guard let extradata = api.av_mallocz(configurationData.count + Int(AV_INPUT_BUFFER_PADDING_SIZE)) else {
                throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not allocate the decoder configuration.")
            }
            configurationData.withUnsafeBytes { bytes in
                guard let source = bytes.baseAddress else { return }
                extradata.copyMemory(from: source, byteCount: bytes.count)
            }
            parameters.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            switch codec {
            case .h264:
                parameters.pointee.codec_id = AV_CODEC_ID_H264
            case .hevc:
                parameters.pointee.codec_id = AV_CODEC_ID_HEVC
                // `hvc1`: the parameter sets live in the sample entry, the tag QuickTime plays.
                parameters.pointee.codec_tag = Self.fourCC("hvc1")
            }
            // Freed with the context (avformat_free_context frees each stream's parameters).
            parameters.pointee.extradata = extradata.assumingMemoryBound(to: UInt8.self)
            parameters.pointee.extradata_size = Int32(configurationData.count)
            parameters.pointee.width = Int32(visibleSize.width)
            parameters.pointee.height = Int32(visibleSize.height)
            stream.pointee.time_base = requestedTimeBase
            return stream
        }

        private static func fourCC(_ code: String) -> UInt32 {
            code.utf8.prefix(4).enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        }

        private static func failure(_ library: FFmpegMuxerLibrary, _ status: Int32, _ step: String) -> TrailError {
            TrailError(
                code: .hostTransportUnavailable,
                message: "libavformat could not \(step): \(library.describe(status)) (\(status)).",
                details: [.init(key: "capability", value: "screenVideo")]
            )
        }
    }
#endif
