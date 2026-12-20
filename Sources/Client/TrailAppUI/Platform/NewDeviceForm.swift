import Foundation
import TrailClient

/// The state of the "new device" sheet: the system is chosen first because it decides which models
/// exist, the model second, the name last because it follows the model.
///
/// The name follows the model until the person writes a name of their own; a name they wrote stays
/// when the model changes. A write that leaves the text as it is (a text field committing on focus
/// loss) is not a name of their own.
public struct NewDeviceForm: Equatable, Sendable {
    public let catalog: TrailPlatformSetupCatalog
    public private(set) var systemID: String
    public private(set) var model: String
    public private(set) var name: String
    private var hasCustomName = false

    public init(catalog: TrailPlatformSetupCatalog?) {
        let catalog = catalog ?? TrailPlatformSetupCatalog()
        self.catalog = catalog
        let systems = catalog.systems
        let first = systems.first { $0.installed && $0.unsupportedReason == nil }
            ?? systems.first { $0.unsupportedReason == nil }
            ?? systems.first
        systemID = first?.version ?? ""
        model = ""
        name = ""
        model = models.first?.id ?? ""
        name = modelName
    }

    public var selectedSystem: TrailPlatformSetupSystem? {
        catalog.systems.first { $0.version == systemID }
    }

    /// The models the selected system runs, in the catalog's order. A system without a list runs
    /// every model.
    public var models: [TrailPlatformSetupModel] {
        guard let ids = selectedSystem?.modelIDs else { return catalog.models }
        let allowed = Set(ids)
        return catalog.models.filter { allowed.contains($0.id) }
    }

    /// Picks a system. The model stays when the system runs it, else the first model it runs.
    public mutating func selectSystem(_ id: String) {
        guard id != systemID else { return }
        systemID = id
        if !models.contains(where: { $0.id == model }) { selectModel(models.first?.id ?? "") }
    }

    public mutating func selectModel(_ id: String) {
        guard id != model else { return }
        model = id
        if !hasCustomName { name = modelName }
    }

    /// The text field wrote `text`. Only a change of the text is the person's own name.
    public mutating func writeName(_ text: String) {
        guard text != name else { return }
        name = text
        hasCustomName = !text.trimmingCharacters(in: .whitespaces).isEmpty && text != modelName
    }

    private var modelName: String {
        catalog.models.first { $0.id == model }?.name ?? ""
    }
}
