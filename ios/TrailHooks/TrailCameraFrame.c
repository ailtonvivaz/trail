#include "TrailCameraFrame.h"

#include <fcntl.h>
#include <pthread.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static const uint8_t *gMap = NULL;
static size_t gMapSize = 0;
// The fd stays OPEN on purpose: it lets each read check the file size and
// remap when the host grows the arena, without depending on the path (which may have been replaced).
static int gFd = -1;
// Protects mapping + fd. A reader and a remap must NOT overlap: whoever is copying pixels
// holds the lock, so a remap's `munmap` never happens under an in-flight copy.
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;

/** (Re)maps the current fd with the size the file has NOW. Call with the lock held. */
static bool trail_frame_map_locked(void) {
  struct stat info;
  if (fstat(gFd, &info) != 0) return false;
  if ((size_t)info.st_size <= sizeof(TrailFrameHeader)) return false;

  void *map = mmap(NULL, (size_t)info.st_size, PROT_READ, MAP_SHARED, gFd, 0);
  if (map == MAP_FAILED) return false;

  if (gMap) munmap((void *)gMap, gMapSize);
  gMap = (const uint8_t *)map;
  gMapSize = (size_t)info.st_size;
  return true;
}

static void trail_frame_close_locked(void) {
  if (gMap) {
    munmap((void *)gMap, gMapSize);
    gMap = NULL;
    gMapSize = 0;
  }
  if (gFd >= 0) {
    close(gFd);
    gFd = -1;
  }
}

bool trail_frame_open(const char *path) {
  pthread_mutex_lock(&gLock);
  trail_frame_close_locked();
  if (!path || !path[0]) {
    pthread_mutex_unlock(&gLock);
    return false;
  }

  gFd = open(path, O_RDONLY);
  if (gFd < 0) {
    pthread_mutex_unlock(&gLock);
    return false;
  }

  bool ok = trail_frame_map_locked();
  if (ok) {
    const TrailFrameHeader *header = (const TrailFrameHeader *)gMap;
    ok = header->magic == TRAIL_FRAME_MAGIC && header->version == TRAIL_FRAME_VERSION;
  }
  if (!ok) trail_frame_close_locked();
  pthread_mutex_unlock(&gLock);
  return ok;
}

void trail_frame_close(void) {
  pthread_mutex_lock(&gLock);
  trail_frame_close_locked();
  pthread_mutex_unlock(&gLock);
}

/**
 * Validates the current frame and returns the header, remapping when the file changed size.
 * Call with the lock held. `NULL` = no usable frame.
 */
static const TrailFrameHeader *trail_frame_header_locked(void) {
  if (!gMap || gFd < 0) return NULL;

  // The size is checked on EVERY read, not only at open. Both reasons were measured:
  //   - the host may have GROWN the file (an image larger than the previous one); without remapping, the declared
  //     payload does not fit in the mapping and the camera goes blind — frozen preview, no error;
  //   - if a writer SHRINKS the file, touching a page past EOF is SIGBUS (`FS pagein
  //     error: 22`) and the user's app DIES. The host contract is grow-only; even so, the cost
  //     of checking is one `fstat` (~1µs) against the chance of taking the target app down.
  struct stat info;
  if (fstat(gFd, &info) != 0) return NULL;
  if ((size_t)info.st_size != gMapSize && !trail_frame_map_locked()) return NULL;

  const TrailFrameHeader *header = (const TrailFrameHeader *)gMap;
  if (header->magic != TRAIL_FRAME_MAGIC || header->version != TRAIL_FRAME_VERSION ||
      header->pixelFormat != 0) {
    return NULL;
  }
  if (header->width == 0 || header->height == 0 || header->bytesPerRow == 0) return NULL;

  // Defense against a file truncated in the middle of a write: the declared payload has to fit
  // in the mapping. Without it, a partial host write would turn into an out-of-range read.
  size_t needed = sizeof(TrailFrameHeader) + (size_t)header->bytesPerRow * header->height;
  if (needed > gMapSize) return NULL;
  return header;
}

bool trail_frame_read(TrailFrameReader reader, void *context) {
  if (!reader) return false;
  pthread_mutex_lock(&gLock);
  const TrailFrameHeader *header = trail_frame_header_locked();
  if (!header) {
    pthread_mutex_unlock(&gLock);
    return false;
  }
  reader(context, gMap + sizeof(TrailFrameHeader), header->width, header->height,
         header->bytesPerRow, header->seq);
  pthread_mutex_unlock(&gLock);
  return true;
}

uint32_t trail_frame_seq(void) {
  pthread_mutex_lock(&gLock);
  const TrailFrameHeader *header = trail_frame_header_locked();
  uint32_t seq = header ? header->seq : 0;
  pthread_mutex_unlock(&gLock);
  return seq;
}
