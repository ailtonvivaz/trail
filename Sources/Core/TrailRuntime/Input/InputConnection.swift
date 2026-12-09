public protocol InputConnection: DeviceSessionConnection {
    /// Who resolves an element-scoped action. `.runtime` asks the Runtime to ground the query
    /// against the Perception snapshot and pass the result in `PlatformInputActionRequest.grounding`.
    var elementGrounding: ElementGrounding { get }
    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult
    func performInteractivePointer(_ event: InteractivePointerEvent) async throws
    /// One edge of a hardware button a person holds live. The caller owns the hold.
    func performHardwareButton(_ button: HardwareButton, phase: HardwareButtonPhase) async throws
    /// A fresh read of the field a `fill` just changed, on the surface this provider resolved it
    /// on. A provider whose elements live on Perception's tree answers `.viaPerception` and the
    /// Runtime reads that tree itself. Reading never mutates; it may be asked more than once.
    func readElementText(_ request: PlatformElementTextReadRequest) async throws -> PlatformElementTextRead
}

public extension InputConnection {
    var elementGrounding: ElementGrounding { .platform }

    func readElementText(_: PlatformElementTextReadRequest) async throws -> PlatformElementTextRead {
        .viaPerception
    }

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
