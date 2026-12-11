#ifndef CTRAIL_FFMPEG_H
#define CTRAIL_FFMPEG_H

/*
 * The FFmpeg calls Trail makes, loaded at run time with dlopen (the way Firefox plays H.264 on
 * Linux): the daemon opens and runs without FFmpeg; only the mirror (encoder) and screen video
 * (MP4 muxer) need it. The headers are FFmpeg 6.1.1's public headers (LGPL 2.1, COPYING.LGPLv2.1),
 * so the struct layouts here match the libraries this loader accepts: libavcodec.so.60,
 * libavformat.so.60, libavutil.so.58, libswscale.so.7.
 */

#include <stddef.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/error.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>

/* The major versions the vendored headers describe. */
#define TRAIL_FFMPEG_AVCODEC_MAJOR 60
#define TRAIL_FFMPEG_AVUTIL_MAJOR 58
#define TRAIL_FFMPEG_SWSCALE_MAJOR 7
#define TRAIL_FFMPEG_AVFORMAT_MAJOR 60

/* Macros Swift cannot import. */
static const int TRAIL_AVERROR_EAGAIN = AVERROR(EAGAIN);
static const int TRAIL_AVERROR_EOF = AVERROR_EOF;
static const int64_t TRAIL_AV_NOPTS_VALUE = AV_NOPTS_VALUE;

/* Only the table's function pointers carry nullability (never NULL once loaded); the FFmpeg
   parameters keep FFmpeg's own unannotated contracts. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"

typedef struct TrailFFmpegAPI {
    unsigned (* _Nonnull avcodec_version)(void);
    const AVCodec *(* _Nonnull avcodec_find_encoder_by_name)(const char *name);
    AVCodecContext *(* _Nonnull avcodec_alloc_context3)(const AVCodec *codec);
    void (* _Nonnull avcodec_free_context)(AVCodecContext **context);
    int (* _Nonnull avcodec_open2)(AVCodecContext *context, const AVCodec *codec, AVDictionary **options);
    int (* _Nonnull avcodec_send_frame)(AVCodecContext *context, const AVFrame *frame);
    int (* _Nonnull avcodec_receive_packet)(AVCodecContext *context, AVPacket *packet);
    const AVCodec *(* _Nonnull avcodec_find_decoder)(enum AVCodecID codec);
    int (* _Nonnull avcodec_parameters_to_context)(AVCodecContext *context, const AVCodecParameters *parameters);
    int (* _Nonnull avcodec_parameters_from_context)(AVCodecParameters *parameters, const AVCodecContext *context);
    int (* _Nonnull avcodec_send_packet)(AVCodecContext *context, const AVPacket *packet);
    int (* _Nonnull avcodec_receive_frame)(AVCodecContext *context, AVFrame *frame);
    AVPacket *(* _Nonnull av_packet_alloc)(void);
    void (* _Nonnull av_packet_free)(AVPacket **packet);
    void (* _Nonnull av_packet_unref)(AVPacket *packet);

    unsigned (* _Nonnull avutil_version)(void);
    AVFrame *(* _Nonnull av_frame_alloc)(void);
    void (* _Nonnull av_frame_free)(AVFrame **frame);
    void (* _Nonnull av_frame_unref)(AVFrame *frame);
    int (* _Nonnull av_frame_get_buffer)(AVFrame *frame, int align);
    int (* _Nonnull av_frame_make_writable)(AVFrame *frame);
    int (* _Nonnull av_dict_set)(AVDictionary **dictionary, const char *key, const char *value, int flags);
    void (* _Nonnull av_dict_free)(AVDictionary **dictionary);
    int (* _Nonnull av_hwdevice_ctx_create)(AVBufferRef **device, enum AVHWDeviceType type, const char *name,
                                  AVDictionary *options, int flags);
    AVBufferRef *(* _Nonnull av_hwframe_ctx_alloc)(AVBufferRef *device);
    int (* _Nonnull av_hwframe_ctx_init)(AVBufferRef *frames);
    int (* _Nonnull av_hwframe_get_buffer)(AVBufferRef *frames, AVFrame *frame, int flags);
    int (* _Nonnull av_hwframe_transfer_data)(AVFrame *destination, const AVFrame *source, int flags);
    AVBufferRef *(* _Nonnull av_buffer_ref)(const AVBufferRef *buffer);
    void (* _Nonnull av_buffer_unref)(AVBufferRef **buffer);
    int (* _Nonnull av_strerror)(int error, char *buffer, size_t size);
    void (* _Nonnull av_log_set_level)(int level);

    unsigned (* _Nonnull swscale_version)(void);
    struct SwsContext *(* _Nonnull sws_getCachedContext)(struct SwsContext *context, int sourceWidth, int sourceHeight,
                                               enum AVPixelFormat sourceFormat, int destinationWidth,
                                               int destinationHeight, enum AVPixelFormat destinationFormat,
                                               int flags, SwsFilter *sourceFilter, SwsFilter *destinationFilter,
                                               const double *parameters);
    int (* _Nonnull sws_scale)(struct SwsContext *context, const uint8_t *const sourceSlices[], const int sourceStrides[],
                     int sourceSliceY, int sourceSliceHeight, uint8_t *const destination[],
                     const int destinationStrides[]);
    void (* _Nonnull sws_freeContext)(struct SwsContext *context);
} TrailFFmpegAPI;

/*
 * Loads the three libraries and every symbol above, once. Returns the filled table, or NULL and a
 * sentence in `error` (the library that is missing, the symbol, or the version found). Thread
 * safe; it loads once per process and later calls return the first outcome.
 */
const TrailFFmpegAPI *_Nullable trail_ffmpeg_load(char *_Nonnull error, size_t errorSize);

/* What writing an MP4 from already encoded H.264/HEVC needs, and joining recorded segments into one
   (remux): no encoder, no scaler, so screen video works on a host with libavformat but without
   libswscale. */
typedef struct TrailFFmpegMuxerAPI {
    unsigned (* _Nonnull avformat_version)(void);
    int (* _Nonnull avformat_alloc_output_context2)(AVFormatContext **context, const AVOutputFormat *format,
                                                    const char *formatName, const char *filename);
    AVStream *(* _Nonnull avformat_new_stream)(AVFormatContext *context, const AVCodec *codec);
    int (* _Nonnull avformat_write_header)(AVFormatContext *context, AVDictionary **options);
    int (* _Nonnull av_write_frame)(AVFormatContext *context, AVPacket *packet);
    int (* _Nonnull av_interleaved_write_frame)(AVFormatContext *context, AVPacket *packet);
    int (* _Nonnull av_write_trailer)(AVFormatContext *context);
    void (* _Nonnull avformat_free_context)(AVFormatContext *context);
    int (* _Nonnull avio_open)(AVIOContext **context, const char *url, int flags);
    int (* _Nonnull avio_closep)(AVIOContext **context);
    int (* _Nonnull avformat_open_input)(AVFormatContext **context, const char *url, const AVInputFormat *format,
                                         AVDictionary **options);
    int (* _Nonnull avformat_find_stream_info)(AVFormatContext *context, AVDictionary **options);
    int (* _Nonnull av_read_frame)(AVFormatContext *context, AVPacket *packet);
    void (* _Nonnull avformat_close_input)(AVFormatContext **context);

    unsigned (* _Nonnull avcodec_version)(void);
    AVPacket *(* _Nonnull av_packet_alloc)(void);
    void (* _Nonnull av_packet_free)(AVPacket **packet);
    int (* _Nonnull av_new_packet)(AVPacket *packet, int size);
    void (* _Nonnull av_packet_unref)(AVPacket *packet);
    int (* _Nonnull avcodec_parameters_copy)(AVCodecParameters *destination, const AVCodecParameters *source);
    void (* _Nonnull av_packet_move_ref)(AVPacket *destination, AVPacket *source);

    unsigned (* _Nonnull avutil_version)(void);
    void *(* _Nonnull av_mallocz)(size_t size);
    int (* _Nonnull av_dict_set)(AVDictionary **dictionary, const char *key, const char *value, int flags);
    void (* _Nonnull av_dict_free)(AVDictionary **dictionary);
    int (* _Nonnull av_strerror)(int error, char *buffer, size_t size);
    int64_t (* _Nonnull av_rescale_q)(int64_t value, AVRational from, AVRational to);
    void (* _Nonnull av_log_set_level)(int level);
} TrailFFmpegMuxerAPI;

/* Loads libavutil, libavcodec and libavformat and the symbols above, once; same contract as
   trail_ffmpeg_load. */
const TrailFFmpegMuxerAPI *_Nullable trail_ffmpeg_load_muxer(char *_Nonnull error, size_t errorSize);

#pragma clang diagnostic pop

#endif /* CTRAIL_FFMPEG_H */
