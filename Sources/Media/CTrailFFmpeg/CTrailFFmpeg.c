#include "CTrailFFmpeg.h"

#include <stdio.h>
#include <string.h>

#if defined(__linux__)
#include <dlfcn.h>
#include <pthread.h>

static void *trail_open(const char *name, char *error, size_t errorSize) {
    void *handle = dlopen(name, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        const char *reason = dlerror();
        snprintf(error, errorSize, "%s could not be loaded: %s", name, reason ? reason : "unknown reason");
    }
    return handle;
}

#define TRAIL_SYMBOL(handle, library, field)                                                       \
    do {                                                                                           \
        void *symbol = dlsym(handle, #field);                                                      \
        if (!symbol) {                                                                             \
            snprintf(error, errorSize, "%s has no symbol %s", library, #field);                    \
            return NULL;                                                                           \
        }                                                                                          \
        *(void **)(&api->field) = symbol;                                                          \
    } while (0)

static int trail_check_major(const char *library, unsigned version, unsigned expected, char *error,
                             size_t errorSize) {
    if ((version >> 16) != expected) {
        snprintf(error, errorSize, "%s is version %u.%u.%u; Trail needs major version %u", library,
                 version >> 16, (version >> 8) & 0xff, version & 0xff, expected);
        return -3;
    }
    return 0;
}

static TrailFFmpegAPI trail_ffmpeg_api;

static const TrailFFmpegAPI *trail_ffmpeg_load_locked(char *error, size_t errorSize) {
    TrailFFmpegAPI *api = &trail_ffmpeg_api;
    /* Dependencies first, so libavcodec resolves against the same libavutil. The handles stay
       open for the life of the process, also when a later step fails: nothing else loads these. */
    void *avutil = trail_open("libavutil.so.58", error, errorSize);
    if (!avutil) return NULL;
    void *swscale = trail_open("libswscale.so.7", error, errorSize);
    if (!swscale) return NULL;
    void *avcodec = trail_open("libavcodec.so.60", error, errorSize);
    if (!avcodec) return NULL;

    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_version);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_find_encoder_by_name);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_alloc_context3);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_free_context);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_open2);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_send_frame);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_receive_packet);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_find_decoder);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_parameters_to_context);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_parameters_from_context);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_send_packet);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_receive_frame);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", av_packet_alloc);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", av_packet_free);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", av_packet_unref);

    TRAIL_SYMBOL(avutil, "libavutil.so.58", avutil_version);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_frame_alloc);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_frame_free);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_frame_unref);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_frame_get_buffer);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_frame_make_writable);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_dict_set);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_dict_free);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_hwdevice_ctx_create);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_hwframe_ctx_alloc);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_hwframe_ctx_init);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_hwframe_get_buffer);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_hwframe_transfer_data);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_buffer_ref);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_buffer_unref);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_strerror);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_log_set_level);

    TRAIL_SYMBOL(swscale, "libswscale.so.7", swscale_version);
    TRAIL_SYMBOL(swscale, "libswscale.so.7", sws_getCachedContext);
    TRAIL_SYMBOL(swscale, "libswscale.so.7", sws_scale);
    TRAIL_SYMBOL(swscale, "libswscale.so.7", sws_freeContext);

    if (trail_check_major("libavcodec", api->avcodec_version(), TRAIL_FFMPEG_AVCODEC_MAJOR, error, errorSize)) return NULL;
    if (trail_check_major("libavutil", api->avutil_version(), TRAIL_FFMPEG_AVUTIL_MAJOR, error, errorSize)) return NULL;
    if (trail_check_major("libswscale", api->swscale_version(), TRAIL_FFMPEG_SWSCALE_MAJOR, error, errorSize)) return NULL;
    return api;
}

static TrailFFmpegMuxerAPI trail_ffmpeg_muxer_api;

static const TrailFFmpegMuxerAPI *trail_ffmpeg_load_muxer_locked(char *error, size_t errorSize) {
    TrailFFmpegMuxerAPI *api = &trail_ffmpeg_muxer_api;
    /* Dependencies first, as in trail_ffmpeg_load; dlopen shares a library both loaders open. */
    void *avutil = trail_open("libavutil.so.58", error, errorSize);
    if (!avutil) return NULL;
    void *avcodec = trail_open("libavcodec.so.60", error, errorSize);
    if (!avcodec) return NULL;
    void *avformat = trail_open("libavformat.so.60", error, errorSize);
    if (!avformat) return NULL;

    TRAIL_SYMBOL(avformat, "libavformat.so.60", avformat_version);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avformat_alloc_output_context2);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avformat_new_stream);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avformat_write_header);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", av_write_frame);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", av_interleaved_write_frame);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", av_write_trailer);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avformat_free_context);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avio_open);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avio_closep);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avformat_open_input);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avformat_find_stream_info);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", av_read_frame);
    TRAIL_SYMBOL(avformat, "libavformat.so.60", avformat_close_input);

    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_version);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", av_packet_alloc);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", av_packet_free);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", av_new_packet);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", av_packet_unref);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", avcodec_parameters_copy);
    TRAIL_SYMBOL(avcodec, "libavcodec.so.60", av_packet_move_ref);

    TRAIL_SYMBOL(avutil, "libavutil.so.58", avutil_version);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_mallocz);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_dict_set);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_dict_free);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_strerror);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_rescale_q);
    TRAIL_SYMBOL(avutil, "libavutil.so.58", av_log_set_level);

    if (trail_check_major("libavformat", api->avformat_version(), TRAIL_FFMPEG_AVFORMAT_MAJOR, error, errorSize)) return NULL;
    if (trail_check_major("libavcodec", api->avcodec_version(), TRAIL_FFMPEG_AVCODEC_MAJOR, error, errorSize)) return NULL;
    if (trail_check_major("libavutil", api->avutil_version(), TRAIL_FFMPEG_AVUTIL_MAJOR, error, errorSize)) return NULL;
    return api;
}

/* Each loader runs once per process, under one lock (the mirror's encoder, the recorder and the
   export can ask at the same time); later calls return the first outcome and its reason. */
static pthread_mutex_t trail_ffmpeg_lock = PTHREAD_MUTEX_INITIALIZER;
static int trail_ffmpeg_tried, trail_ffmpeg_muxer_tried;
static const TrailFFmpegAPI *trail_ffmpeg_result;
static const TrailFFmpegMuxerAPI *trail_ffmpeg_muxer_result;
static char trail_ffmpeg_reason[512], trail_ffmpeg_muxer_reason[512];

const TrailFFmpegAPI *trail_ffmpeg_load(char *error, size_t errorSize) {
    pthread_mutex_lock(&trail_ffmpeg_lock);
    if (!trail_ffmpeg_tried) {
        trail_ffmpeg_result = trail_ffmpeg_load_locked(trail_ffmpeg_reason, sizeof trail_ffmpeg_reason);
        trail_ffmpeg_tried = 1;
    }
    const TrailFFmpegAPI *result = trail_ffmpeg_result;
    if (!result) snprintf(error, errorSize, "%s", trail_ffmpeg_reason);
    pthread_mutex_unlock(&trail_ffmpeg_lock);
    return result;
}

const TrailFFmpegMuxerAPI *trail_ffmpeg_load_muxer(char *error, size_t errorSize) {
    pthread_mutex_lock(&trail_ffmpeg_lock);
    if (!trail_ffmpeg_muxer_tried) {
        trail_ffmpeg_muxer_result =
            trail_ffmpeg_load_muxer_locked(trail_ffmpeg_muxer_reason, sizeof trail_ffmpeg_muxer_reason);
        trail_ffmpeg_muxer_tried = 1;
    }
    const TrailFFmpegMuxerAPI *result = trail_ffmpeg_muxer_result;
    if (!result) snprintf(error, errorSize, "%s", trail_ffmpeg_muxer_reason);
    pthread_mutex_unlock(&trail_ffmpeg_lock);
    return result;
}

#else

const TrailFFmpegAPI *trail_ffmpeg_load(char *error, size_t errorSize) {
    snprintf(error, errorSize, "FFmpeg is loaded only on Linux");
    return NULL;
}

const TrailFFmpegMuxerAPI *trail_ffmpeg_load_muxer(char *error, size_t errorSize) {
    snprintf(error, errorSize, "FFmpeg is loaded only on Linux");
    return NULL;
}

#endif
