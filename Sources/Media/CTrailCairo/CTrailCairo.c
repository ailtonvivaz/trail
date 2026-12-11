#include "CTrailCairo.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__linux__)
#include <dlfcn.h>

#define TRAIL_CAIRO_LIBRARY "libcairo.so.2"
/* cairo_image_surface_create_for_data's stride rule and PNG streams as Trail uses them: 1.12. */
#define TRAIL_CAIRO_MINIMUM_VERSION 11200

#define TRAIL_SYMBOL(handle, field)                                                                \
    do {                                                                                           \
        void *symbol = dlsym(handle, #field);                                                      \
        if (!symbol) {                                                                             \
            snprintf(error, errorSize, "%s has no symbol %s", TRAIL_CAIRO_LIBRARY, #field);        \
            return NULL;                                                                           \
        }                                                                                          \
        *(void **)(&api->field) = symbol;                                                          \
    } while (0)

static TrailCairoAPI trail_cairo_api;
static int trail_cairo_loaded;

const TrailCairoAPI *trail_cairo_load(char *error, size_t errorSize) {
    if (trail_cairo_loaded) return &trail_cairo_api;
    TrailCairoAPI *api = &trail_cairo_api;
    /* The handle stays open for the life of the process: nothing else loads cairo here. */
    void *handle = dlopen(TRAIL_CAIRO_LIBRARY, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        const char *reason = dlerror();
        snprintf(error, errorSize, "%s could not be loaded: %s", TRAIL_CAIRO_LIBRARY,
                 reason ? reason : "unknown reason");
        return NULL;
    }
    TRAIL_SYMBOL(handle, cairo_version);
    int version = api->cairo_version();
    if (version < TRAIL_CAIRO_MINIMUM_VERSION) {
        snprintf(error, errorSize, "%s is version %d.%d.%d; Trail needs 1.12 or later", TRAIL_CAIRO_LIBRARY,
                 version / 10000, (version / 100) % 100, version % 100);
        return NULL;
    }
    TRAIL_SYMBOL(handle, cairo_image_surface_create);
    TRAIL_SYMBOL(handle, cairo_image_surface_create_for_data);
    TRAIL_SYMBOL(handle, cairo_format_stride_for_width);
    TRAIL_SYMBOL(handle, cairo_image_surface_get_width);
    TRAIL_SYMBOL(handle, cairo_image_surface_get_height);
    TRAIL_SYMBOL(handle, cairo_image_surface_get_stride);
    TRAIL_SYMBOL(handle, cairo_image_surface_get_data);
    TRAIL_SYMBOL(handle, cairo_surface_destroy);
    TRAIL_SYMBOL(handle, cairo_surface_status);
    TRAIL_SYMBOL(handle, cairo_surface_flush);
    TRAIL_SYMBOL(handle, cairo_surface_mark_dirty);
    TRAIL_SYMBOL(handle, cairo_create);
    TRAIL_SYMBOL(handle, cairo_destroy);
    TRAIL_SYMBOL(handle, cairo_status);
    TRAIL_SYMBOL(handle, cairo_save);
    TRAIL_SYMBOL(handle, cairo_restore);
    TRAIL_SYMBOL(handle, cairo_translate);
    TRAIL_SYMBOL(handle, cairo_scale);
    TRAIL_SYMBOL(handle, cairo_rotate);
    TRAIL_SYMBOL(handle, cairo_set_source_rgba);
    TRAIL_SYMBOL(handle, cairo_set_source_surface);
    TRAIL_SYMBOL(handle, cairo_get_source);
    TRAIL_SYMBOL(handle, cairo_pattern_set_filter);
    TRAIL_SYMBOL(handle, cairo_pattern_set_extend);
    TRAIL_SYMBOL(handle, cairo_set_operator);
    TRAIL_SYMBOL(handle, cairo_push_group);
    TRAIL_SYMBOL(handle, cairo_pop_group_to_source);
    TRAIL_SYMBOL(handle, cairo_paint);
    TRAIL_SYMBOL(handle, cairo_paint_with_alpha);
    TRAIL_SYMBOL(handle, cairo_mask_surface);
    TRAIL_SYMBOL(handle, cairo_new_path);
    TRAIL_SYMBOL(handle, cairo_move_to);
    TRAIL_SYMBOL(handle, cairo_line_to);
    TRAIL_SYMBOL(handle, cairo_curve_to);
    TRAIL_SYMBOL(handle, cairo_arc);
    TRAIL_SYMBOL(handle, cairo_close_path);
    TRAIL_SYMBOL(handle, cairo_rectangle);
    TRAIL_SYMBOL(handle, cairo_set_line_width);
    TRAIL_SYMBOL(handle, cairo_fill);
    TRAIL_SYMBOL(handle, cairo_stroke);
    TRAIL_SYMBOL(handle, cairo_clip);
    TRAIL_SYMBOL(handle, cairo_image_surface_create_from_png_stream);
    TRAIL_SYMBOL(handle, cairo_surface_write_to_png_stream);
    trail_cairo_loaded = 1;
    return api;
}

#else

const TrailCairoAPI *trail_cairo_load(char *error, size_t errorSize) {
    snprintf(error, errorSize, "cairo is loaded on Linux only");
    return NULL;
}

#endif

/* cairo's error status for a read or write that failed. */
#define TRAIL_CAIRO_STATUS_READ_ERROR 10
#define TRAIL_CAIRO_STATUS_WRITE_ERROR 11
#define TRAIL_CAIRO_STATUS_NO_MEMORY 1

typedef struct {
    const unsigned char *bytes;
    size_t length;
    size_t offset;
} TrailCairoReader;

static cairo_status_t trail_cairo_read(void *closure, unsigned char *data, unsigned int length) {
    TrailCairoReader *reader = closure;
    if (reader->length - reader->offset < length) return TRAIL_CAIRO_STATUS_READ_ERROR;
    memcpy(data, reader->bytes + reader->offset, length);
    reader->offset += length;
    return TRAIL_CAIRO_STATUS_SUCCESS;
}

cairo_surface_t *trail_cairo_surface_from_png(const TrailCairoAPI *api, const unsigned char *bytes, size_t length) {
    TrailCairoReader reader = {bytes, length, 0};
    return api->cairo_image_surface_create_from_png_stream(trail_cairo_read, &reader);
}

typedef struct {
    unsigned char *bytes;
    size_t length;
    size_t capacity;
} TrailCairoWriter;

static cairo_status_t trail_cairo_write(void *closure, const unsigned char *data, unsigned int length) {
    TrailCairoWriter *writer = closure;
    if (writer->capacity - writer->length < length) {
        size_t capacity = writer->capacity ? writer->capacity : 64 * 1024;
        while (capacity - writer->length < length) capacity *= 2;
        unsigned char *grown = realloc(writer->bytes, capacity);
        if (!grown) return TRAIL_CAIRO_STATUS_NO_MEMORY;
        writer->bytes = grown;
        writer->capacity = capacity;
    }
    memcpy(writer->bytes + writer->length, data, length);
    writer->length += length;
    return TRAIL_CAIRO_STATUS_SUCCESS;
}

int trail_cairo_surface_to_png(const TrailCairoAPI *api, cairo_surface_t *surface, unsigned char **bytes,
                               size_t *length) {
    TrailCairoWriter writer = {NULL, 0, 0};
    cairo_status_t status = api->cairo_surface_write_to_png_stream(surface, trail_cairo_write, &writer);
    if (status != TRAIL_CAIRO_STATUS_SUCCESS) {
        free(writer.bytes);
        *bytes = NULL;
        *length = 0;
        return status ? status : TRAIL_CAIRO_STATUS_WRITE_ERROR;
    }
    *bytes = writer.bytes;
    *length = writer.length;
    return 0;
}

void trail_cairo_free(void *pointer) { free(pointer); }

#if defined(__linux__)
/* libwebp's simple decoding API (decode.h), stable across libwebp 0.x and 1.x. */
typedef int (*TrailWebPGetInfo)(const unsigned char *data, size_t size, int *width, int *height);
typedef unsigned char *(*TrailWebPDecodeBGRAInto)(const unsigned char *data, size_t size, unsigned char *output,
                                                  size_t outputSize, int stride);

static TrailWebPGetInfo trail_webp_get_info;
static TrailWebPDecodeBGRAInto trail_webp_decode_bgra_into;

static int trail_webp_load(char *error, size_t errorSize) {
    if (trail_webp_decode_bgra_into) return 0;
    void *handle = dlopen("libwebp.so.7", RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        const char *reason = dlerror();
        snprintf(error, errorSize, "libwebp.so.7 could not be loaded: %s", reason ? reason : "unknown reason");
        return -1;
    }
    *(void **)(&trail_webp_get_info) = dlsym(handle, "WebPGetInfo");
    *(void **)(&trail_webp_decode_bgra_into) = dlsym(handle, "WebPDecodeBGRAInto");
    if (!trail_webp_get_info || !trail_webp_decode_bgra_into) {
        trail_webp_decode_bgra_into = NULL;
        snprintf(error, errorSize, "libwebp.so.7 has no WebPGetInfo or WebPDecodeBGRAInto");
        return -1;
    }
    return 0;
}

cairo_surface_t *trail_cairo_surface_from_webp(const TrailCairoAPI *api, const unsigned char *bytes, size_t length,
                                               char *error, size_t errorSize) {
    if (trail_webp_load(error, errorSize) != 0) return NULL;
    int width = 0, height = 0;
    if (!trail_webp_get_info(bytes, length, &width, &height) || width <= 0 || height <= 0) {
        snprintf(error, errorSize, "the WebP image could not be read");
        return NULL;
    }
    cairo_surface_t *surface = api->cairo_image_surface_create(TRAIL_CAIRO_FORMAT_ARGB32, width, height);
    if (!surface || api->cairo_surface_status(surface) != TRAIL_CAIRO_STATUS_SUCCESS) {
        api->cairo_surface_destroy(surface);
        snprintf(error, errorSize, "no surface for a %dx%d WebP image", width, height);
        return NULL;
    }
    api->cairo_surface_flush(surface);
    unsigned char *pixels = api->cairo_image_surface_get_data(surface);
    int stride = api->cairo_image_surface_get_stride(surface);
    if (!pixels || !trail_webp_decode_bgra_into(bytes, length, pixels, (size_t)stride * (size_t)height, stride)) {
        api->cairo_surface_destroy(surface);
        snprintf(error, errorSize, "the WebP image did not decode");
        return NULL;
    }
    /* cairo's ARGB32 is premultiplied (BGRA in memory on little-endian hosts); libwebp gives straight alpha. */
    for (int y = 0; y < height; y++) {
        unsigned char *row = pixels + (size_t)y * (size_t)stride;
        for (int x = 0; x < width; x++) {
            unsigned char *p = row + x * 4;
            unsigned alpha = p[3];
            if (alpha == 255) continue;
            p[0] = (unsigned char)((p[0] * alpha + 127) / 255);
            p[1] = (unsigned char)((p[1] * alpha + 127) / 255);
            p[2] = (unsigned char)((p[2] * alpha + 127) / 255);
        }
    }
    api->cairo_surface_mark_dirty(surface);
    return surface;
}
#else
cairo_surface_t *trail_cairo_surface_from_webp(const TrailCairoAPI *api, const unsigned char *bytes, size_t length,
                                               char *error, size_t errorSize) {
    (void)api; (void)bytes; (void)length;
    snprintf(error, errorSize, "libwebp is loaded on Linux only");
    return NULL;
}
#endif
