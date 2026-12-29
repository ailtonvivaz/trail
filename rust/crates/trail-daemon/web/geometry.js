// How a streamed picture, the device's frame and the way the device is held fit together. Turns are clockwise quarters.
// The same rules as the apps' `ScreenOrientationReconciler`, `HeldDeviceView` and `PhysicalAndroidHold`.

const HELD = ['portrait', 'landscapeRight', 'portraitUpsideDown', 'landscapeLeft']
export const heldName = turns => HELD[(turns % 4 + 4) % 4]
export const turnsOf = orientation => {
  const turns = HELD.indexOf(orientation)
  return turns < 0 ? null : turns
}
const isSideways = turns => turns % 2 !== 0

export const isFoldable = geometry => (geometry?.display?.panelCount ?? 1) > 1
const contentTurns = geometry => geometry?.display?.contentRotation ?? 0

/** A shell drawn for `frame` is still this screen's, as drawn or once turned. */
export const sameDrawing = (frame, screen) =>
  frame.scale === screen.scale && frame.orientation === screen.orientation
  && frame.pixelSize?.width === screen.pixelSize?.width && frame.pixelSize?.height === screen.pixelSize?.height
export function sameDevice(frame, screen) {
  const a = frame.pixelSize, b = screen.pixelSize
  if (!a || !b) return true
  return a.width === b.width && a.height === b.height || a.width === b.height && a.height === b.width
}

export const shellTurns = geometry => isFoldable(geometry) ? 0 : contentTurns(geometry)

function uprightTurns(picture, screen, content) {
  if (!screen?.pixelSize) return 0
  const { width, height } = screen.pixelSize, held = screen.devicePhysicalOrientation
  if (picture.width === width && picture.height === height) {
    if (content === 2) return 2
    return content === 0 && isFoldable(screen) && held === 'portraitUpsideDown' ? 2 : 0
  }
  if (picture.width !== height || picture.height !== width) return 0
  if (isSideways(content)) return content
  return { landscapeLeft: 3, landscapeRight: 1, portraitUpsideDown: 2 }[held] ?? 0
}

/** How the picture turns to lie in the shell; `shell` null without one. The picture's own turn goes with its frames, so it wins. */
export function pictureTurns({ picture, screen, shell, android, foldable }) {
  const declared = picture.turns ?? (screen ? contentTurns(screen) : null)
  const turns = uprightTurns(picture, screen, declared ?? 0)
  if (shell === null || foldable || declared === null) return turns
  const behind = (shell - declared + 4) % 4
  return android ? behind : (turns + behind) % 4
}

/** An iOS panel's own buffer under an upside-down interface: its points are half a turn from the upright ones. */
export function isHalfTurned({ picture, screen, android }) {
  if (android || !screen?.pixelSize) return false
  return picture.width === screen.pixelSize.width && picture.height === screen.pixelSize.height
    && (picture.turns ?? contentTurns(screen)) === 2
}

/** The upright device point (0…1) under a point of the shell's screen (0…1). */
export function devicePoint({ x, y }, turns, halfTurned) {
  const point = [{ x, y }, { x: y, y: 1 - x }, { x: 1 - x, y: 1 - y }, { x: 1 - y, y: x }][turns]
  return halfTurned ? { x: 1 - point.x, y: 1 - point.y } : point
}

/** The other way around. */
export function screenPoint(point, turns, halfTurned) {
  const { x, y } = halfTurned ? { x: 1 - point.x, y: 1 - point.y } : point
  return [{ x, y }, { x: 1 - y, y: x }, { x: 1 - x, y: 1 - y }, { x: y, y: 1 - x }][turns]
}

/** How the device is held on screen; null while nothing tells (the shell shows as drawn). */
export function heldTurns({ physicalAndroid, asked, lock, screen, picture }) {
  if (!physicalAndroid) return isFoldable(screen) ? null : asked ?? turnsOf(screen?.devicePhysicalOrientation)
  if (asked !== null) return asked
  if (lock && !lock.automatic && lock.lockedTurns !== undefined) return (4 - lock.lockedTurns) % 4
  return turnsOf(screen?.devicePhysicalOrientation) ?? picture?.turns ?? (screen ? contentTurns(screen) : null)
}

/** The running angle nearest to `angle` that shows `turns`, so a turn goes the short way. */
export function nearestAngle(angle, turns) {
  const target = turns * 90
  return target + Math.round((angle - target) / 360) * 360
}
