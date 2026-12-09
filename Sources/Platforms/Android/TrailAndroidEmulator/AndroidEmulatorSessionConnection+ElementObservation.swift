import Foundation
import TrailRuntime

/// Android resolves `accessibility` element input in the Runner, on the same AccessibilityService
/// tree Perception reads. So the Runtime may ground a query there itself (the tolerant search, D8).
///
/// Android has no `ElementObservationConnection` on purpose: "is it covered" is the tap's own tree
/// rule (`CoverageRule`) over that same tree, for the tap, the element wait and scroll-into-view
/// alike. A second answer from the Runner's hit-test returns the deepest node at the point (a
/// React Native seat's unlabeled SVG path), which has no identity to match back to the element it
/// belongs to, so it called a tappable element covered by its own content.
extension AndroidEmulatorSessionConnection: PerceptionTreeElementInput {}
