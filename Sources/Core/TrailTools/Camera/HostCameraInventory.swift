import Foundation

/// One Mac camera as the host's capture framework sees it: its stable unique ID, display name and
/// nature. A provider whose device reads the Mac camera itself (the Android Emulator) joins its own
/// catalog to these entries by `uniqueID`.
public struct HostCameraInventoryEntry: Hashable, Sendable {
    public let uniqueID: String
    public let name: String
    public let kind: HostCameraKind

    public init(uniqueID: String, name: String, kind: HostCameraKind) {
        self.uniqueID = uniqueID
        self.name = name
        self.kind = kind
    }
}

/// The host's camera grant and inventory, injected by the composition root. One implementation
/// classifies cameras for every platform, so a camera's kind never depends on which device asks.
public protocol HostCameraInventory: Sendable {
    func authorization() -> HostCameraAuthorizationState
    /// Asks the user only while a webcam source is being chosen; discovery never prompts.
    func requestAuthorizationIfNeeded() async -> HostCameraAuthorizationState
    func entries() -> [HostCameraInventoryEntry]
}
