// Trail synthetic camera on the iOS Simulator (guest side). See TrailCameraHook.m for the
// design and the coverage boundary.
#ifndef TRAIL_CAMERA_H
#define TRAIL_CAMERA_H

/**
 * Installs the camera swizzles. No-op when `TRAIL_CAMERA_CONFIG` is not in the environment —
 * the dylib stays inert for anything that is not a target. Called by the constructor AFTER the
 * bundle-id gate (TrailHooksGate.h).
 */
void trail_camera_install(void);

/**
 * Writes the proof that the swizzles were installed in THIS process. Uses Foundation and so
 * must only be called after dyld has released its locks (the entry point's background queue).
 */
void trail_camera_write_handshake_once(void);

#endif
