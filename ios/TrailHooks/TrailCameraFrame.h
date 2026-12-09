// Frame transport from host to app in the simulator.
//
// Format: a memory-mapped (mmap) file with a fixed header + BGRA payload. The daemon writes, the
// dylib inside the app reads. A file (instead of a socket per frame) because:
//   - the app in the simulator sees the host filesystem (it is the same kernel);
//   - a static source (image) writes ONCE and the app rereads it with no round trip;
//   - `seq` in the header lets the consumer detect a new frame without an external signal.
//
// A zero-copy `IOSurface` ring is a possible OPTIMIZATION for live sources (video/webcam):
// for a static image there is nothing to optimize — the cost per frame is a copy from an
// already mapped buffer. Swapping it in would be local to this file.

#ifndef TRAIL_FRAME_H
#define TRAIL_FRAME_H

#include <stdbool.h>
#include <stdint.h>

#define TRAIL_FRAME_MAGIC 0x544D4652u /* "TMFR" */
#define TRAIL_FRAME_VERSION 1u

typedef struct {
  uint32_t magic;
  uint32_t version;
  uint32_t width;
  uint32_t height;
  uint32_t bytesPerRow;
  /** Increments on every write: the consumer compares it to know whether there is a new frame. */
  uint32_t seq;
  /** 0 = BGRA32 (the only one supported today; matches kCVPixelFormatType_32BGRA). */
  uint32_t pixelFormat;
  uint32_t reserved;
} TrailFrameHeader;

/** Opens (mmap read-only) the frame file. `false` = absent/invalid → camera inactive. */
bool trail_frame_open(const char *path);

/** Closes the mapping. Idempotent. */
void trail_frame_close(void);

/**
 * Callback that receives the BGRA payload of the current frame. The pointer is valid **only during the call**.
 */
typedef void (*TrailFrameReader)(void *context, const uint8_t *pixels, uint32_t width,
                                uint32_t height, uint32_t bytesPerRow, uint32_t seq);

/**
 * Reads the current frame, handing the pixels to the callback, with the mapping locked during the call.
 * `false` = there was no valid frame (the callback was not called).
 *
 * Warning: it is a callback, not "returns a pointer", for a measured reason: three pumps (preview 30fps,
 * frames 20fps, metadata 4fps) read in parallel, and the mapping can be REPLACED in the middle (the host grows
 * the file, or the config points to another frame). When `trail_frame_pixels` returned a pointer, the
 * remap's `munmap` happened while another thread was copying from it → `SIGSEGV` in `_platform_memmove`
 * inside `TrailVideoPump` (a real crash). With the callback, no pointer into the
 * mapping escapes the lock.
 */
bool trail_frame_read(TrailFrameReader reader, void *context);

/** `seq` of the current frame, 0 when there is no frame. Cheap: does not copy the payload. */
uint32_t trail_frame_seq(void);

#endif
