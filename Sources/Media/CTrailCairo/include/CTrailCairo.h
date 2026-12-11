#ifndef CTRAIL_CAIRO_H
#define CTRAIL_CAIRO_H

/* The part of cairo's public API Trail draws Captures with off the Mac, loaded at run time from
   libcairo.so.2 (`trail_cairo_load`): building needs no cairo headers and the daemon starts without
   the library. Every cairo object is opaque and its enums are ABI since cairo 1.0; the declarations
   below follow cairo 1.18.0's cairo.h (checked against the release tarball, SHA-256
   243a0736b978a33dee29f9cca7521733b78a65b5418206fef7bd1c3d4cf10b64). */

#include <stddef.h>

typedef struct _cairo cairo_t;
typedef struct _cairo_surface cairo_surface_t;
typedef struct _cairo_pattern cairo_pattern_t;

typedef int cairo_status_t;
typedef int cairo_format_t;
typedef int cairo_operator_t;
typedef int cairo_filter_t;
typedef int cairo_extend_t;

#define TRAIL_CAIRO_STATUS_SUCCESS 0

#define TRAIL_CAIRO_FORMAT_ARGB32 0
#define TRAIL_CAIRO_FORMAT_A8 2

#define TRAIL_CAIRO_OPERATOR_CLEAR 0
#define TRAIL_CAIRO_OPERATOR_SOURCE 1
#define TRAIL_CAIRO_OPERATOR_OVER 2
#define TRAIL_CAIRO_OPERATOR_IN 3
#define TRAIL_CAIRO_OPERATOR_DEST_OUT 9

#define TRAIL_CAIRO_FILTER_GOOD 1
#define TRAIL_CAIRO_FILTER_BEST 2

#define TRAIL_CAIRO_EXTEND_NONE 0
#define TRAIL_CAIRO_EXTEND_PAD 3

typedef struct TrailCairoAPI {
    int (*cairo_version)(void);

    cairo_surface_t *_Nullable (*cairo_image_surface_create)(cairo_format_t format, int width, int height);
    cairo_surface_t *_Nullable (*cairo_image_surface_create_for_data)(
        unsigned char *_Nonnull data, cairo_format_t format, int width, int height, int stride);
    int (*cairo_format_stride_for_width)(cairo_format_t format, int width);
    int (*cairo_image_surface_get_width)(cairo_surface_t *_Nonnull surface);
    int (*cairo_image_surface_get_height)(cairo_surface_t *_Nonnull surface);
    int (*cairo_image_surface_get_stride)(cairo_surface_t *_Nonnull surface);
    unsigned char *_Nullable (*cairo_image_surface_get_data)(cairo_surface_t *_Nonnull surface);
    void (*cairo_surface_destroy)(cairo_surface_t *_Nullable surface);
    cairo_status_t (*cairo_surface_status)(cairo_surface_t *_Nonnull surface);
    void (*cairo_surface_flush)(cairo_surface_t *_Nonnull surface);
    void (*cairo_surface_mark_dirty)(cairo_surface_t *_Nonnull surface);

    cairo_t *_Nullable (*cairo_create)(cairo_surface_t *_Nonnull target);
    void (*cairo_destroy)(cairo_t *_Nullable cr);
    cairo_status_t (*cairo_status)(cairo_t *_Nonnull cr);
    void (*cairo_save)(cairo_t *_Nonnull cr);
    void (*cairo_restore)(cairo_t *_Nonnull cr);
    void (*cairo_translate)(cairo_t *_Nonnull cr, double tx, double ty);
    void (*cairo_scale)(cairo_t *_Nonnull cr, double sx, double sy);
    void (*cairo_rotate)(cairo_t *_Nonnull cr, double angle);

    void (*cairo_set_source_rgba)(cairo_t *_Nonnull cr, double red, double green, double blue, double alpha);
    void (*cairo_set_source_surface)(cairo_t *_Nonnull cr, cairo_surface_t *_Nonnull surface, double x, double y);
    cairo_pattern_t *_Nullable (*cairo_get_source)(cairo_t *_Nonnull cr);
    void (*cairo_pattern_set_filter)(cairo_pattern_t *_Nonnull pattern, cairo_filter_t filter);
    void (*cairo_pattern_set_extend)(cairo_pattern_t *_Nonnull pattern, cairo_extend_t extend);
    void (*cairo_set_operator)(cairo_t *_Nonnull cr, cairo_operator_t op);
    void (*cairo_push_group)(cairo_t *_Nonnull cr);
    void (*cairo_pop_group_to_source)(cairo_t *_Nonnull cr);

    void (*cairo_paint)(cairo_t *_Nonnull cr);
    void (*cairo_paint_with_alpha)(cairo_t *_Nonnull cr, double alpha);
    void (*cairo_mask_surface)(cairo_t *_Nonnull cr, cairo_surface_t *_Nonnull surface, double x, double y);

    void (*cairo_new_path)(cairo_t *_Nonnull cr);
    void (*cairo_move_to)(cairo_t *_Nonnull cr, double x, double y);
    void (*cairo_line_to)(cairo_t *_Nonnull cr, double x, double y);
    void (*cairo_curve_to)(cairo_t *_Nonnull cr, double x1, double y1, double x2, double y2, double x3, double y3);
    void (*cairo_arc)(cairo_t *_Nonnull cr, double xc, double yc, double radius, double angle1, double angle2);
    void (*cairo_close_path)(cairo_t *_Nonnull cr);
    void (*cairo_rectangle)(cairo_t *_Nonnull cr, double x, double y, double width, double height);
    void (*cairo_set_line_width)(cairo_t *_Nonnull cr, double width);
    void (*cairo_fill)(cairo_t *_Nonnull cr);
    void (*cairo_stroke)(cairo_t *_Nonnull cr);
    void (*cairo_clip)(cairo_t *_Nonnull cr);

    cairo_surface_t *_Nullable (*cairo_image_surface_create_from_png_stream)(
        cairo_status_t (*_Nonnull read)(void *_Nullable closure, unsigned char *_Nonnull data, unsigned int length),
        void *_Nullable closure);
    cairo_status_t (*cairo_surface_write_to_png_stream)(
        cairo_surface_t *_Nonnull surface,
        cairo_status_t (*_Nonnull write)(void *_Nullable closure, const unsigned char *_Nonnull data, unsigned int length),
        void *_Nullable closure);
} TrailCairoAPI;

/* Loads libcairo.so.2 once (the handle stays open). NULL with the reason in `error` when the library
   or a symbol is missing, or the library is older than cairo 1.12. */
const TrailCairoAPI *_Nullable trail_cairo_load(char *_Nonnull error, size_t errorSize);

/* A PNG in memory as an ARGB32 surface; NULL when cairo cannot read it (the caller checks status). */
cairo_surface_t *_Nullable trail_cairo_surface_from_png(
    const TrailCairoAPI *_Nonnull api, const unsigned char *_Nonnull bytes, size_t length);

/* `surface` as PNG bytes in a malloc'd buffer the caller frees with `trail_cairo_free`. Zero on success. */
int trail_cairo_surface_to_png(
    const TrailCairoAPI *_Nonnull api,
    cairo_surface_t *_Nonnull surface,
    unsigned char *_Nullable *_Nonnull bytes,
    size_t *_Nonnull length);

/* A WebP in memory (frame art the daemon downloads is WebP) as an ARGB32 surface, decoded with
   libwebp.so.7 loaded at run time. NULL with the reason in `error` when libwebp is missing or the
   image does not decode. */
cairo_surface_t *_Nullable trail_cairo_surface_from_webp(
    const TrailCairoAPI *_Nonnull api,
    const unsigned char *_Nonnull bytes,
    size_t length,
    char *_Nonnull error,
    size_t errorSize);

void trail_cairo_free(void *_Nullable pointer);

#endif
