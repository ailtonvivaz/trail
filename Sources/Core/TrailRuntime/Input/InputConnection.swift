public protocol InputConnection: DeviceSessionConnection {
    /// Who resolves an element-scoped action. `.runtime` asks the Runtime to ground the query
    /// against the Perception snapshot and pass the result in `PlatformInputActionRequest.grounding`.
    var elementGrounding: ElementGrounding { get }
    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult
    func performInteractivePointer(_ event: InteractivePointerEvent) async throws
    /// One edge of a hardware button a person holds live. The caller owns the hold.
    func performHardwareButton(_ button: HardwareButton, phase: HardwareButtonPhase) async throws
}

public extension InputConnection {
    var elementGrounding: ElementGrounding { .platform }

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        throw TrailError(
            code: .inputUnsupported,
            message: "Interactive pointer input is unavailable for this device provider.",
            details: [.init(key: "capability", value: "interactivePointer")]
        )
    }

    func performHardwareButton(_ button: HardwareButton, phase _: HardwareButtonPhase) async throws {
        throw TrailError(
            code: .inputUnsupported,
            message: "Hardware buttons are unavailable for this device provider.",
            details: [
                .init(key: "capability", value: "hardwareButton"),
                .init(key: "button", value: button.rawValue),
            ]
        )
    }
}
