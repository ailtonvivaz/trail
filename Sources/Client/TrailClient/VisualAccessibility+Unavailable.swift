#if !canImport(CoreImage)
    import Foundation

    // The vision simulation stays on the Mac (CoreImage) for now.
    extension ScreenCapture {
        /// Off the Mac there is no vision simulation; asking for one fails before anything is reduced.
        public func png(simulating simulation: VisualAccessibilitySimulation) throws -> Data {
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "Vision simulation is available only when Trail runs on a Mac."
            )
        }
    }
#endif
