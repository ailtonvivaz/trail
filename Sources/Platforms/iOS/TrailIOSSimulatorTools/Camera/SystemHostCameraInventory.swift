import Foundation
import TrailTools

/// The Mac's cameras through AVFoundation, shared with providers on other platforms so a camera's
/// kind and Trail's camera grant read the same everywhere.
public struct SystemHostCameraInventory: HostCameraInventory {
    public init() {}

    public func authorization() -> HostCameraAuthorizationState {
        Self.state(CameraHostCatalog.authorization())
    }

    public func requestAuthorizationIfNeeded() async -> HostCameraAuthorizationState {
        Self.state(await CameraHostCatalog.requestAuthorizationIfNeeded())
    }

    public func entries() -> [HostCameraInventoryEntry] {
        CameraHostCatalog.devices().map {
            HostCameraInventoryEntry(uniqueID: $0.id, name: $0.name, kind: Self.kind($0.kind))
        }
    }

    static func state(_ authorization: CameraHostAuthorization) -> HostCameraAuthorizationState {
        switch authorization {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        }
    }

    static func kind(_ kind: CameraHostDevice.Kind) -> HostCameraKind {
        switch kind {
        case .builtIn: .builtIn
        case .external: .external
        case .continuity: .continuity
        case .deskView: .deskView
        case .virtual: .virtual
        }
    }
}
