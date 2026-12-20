import Foundation
import TrailClient

/// The state of the "new device" sheet: the system is chosen first because it decides which models
/// exist, the model second, the name last because it follows the model.
///
/// The name follows the model until the person writes a name of their own; a name they wrote stays
/// when the model changes. A write that leaves the text as it is (a text field committing on focus
/// loss) is not a name of their own.
public struct NewDeviceForm: Equatable, Sendable {
    public private(set) var catalog: TrailPlatformSetupCatalog
    public private(set) var systemID: String
    public private(set) var model: String
    public private(set) var name: String
    private var hasCustomName = false

    public init(catalog: TrailPlatformSetupCatalog?) {
        self.catalog = catalog ?? TrailPlatformSetupCatalog()
        systemID = ""
        model = ""
        name = ""
        chooseDefaults()
    }

    /// The daemon sent a newer catalog (it loaded, a system finished installing). The choices stay
    /// when the catalog still has them; a system or model that is gone falls back to a default.
    public mutating func update(catalog newCatalog: TrailPlatformSetupCatalog?) {
        let newCatalog = newCatalog ?? TrailPlatformSetupCatalog()
        guard newCatalog != catalog else { return }
        catalog = newCatalog
        if !catalog.systems.contains(where: { $0.version == systemID }) {
            chooseDefaults()
        } else if !models.contains(where: { $0.id == model }) {
            selectModel(models.first?.id ?? "")
        } else if !hasCustomName {
            name = modelName
        }
    }

    private mutating func chooseDefaults() {
        let systems = catalog.systems
        let first = systems.first { $0.installed && $0.unsupportedReason == nil }
            ?? systems.first { $0.unsupportedReason == nil }
            ?? systems.first
        systemID = first?.version ?? ""
        model = models.first?.id ?? ""
        if !hasCustomName || name.isEmpty { name = modelName }
    }

    public var selectedSystem: TrailPlatformSetupSystem? {
        catalog.systems.first { $0.version == systemID }
    }

    /// The models the selected system runs, in the catalog's order. A system without a list runs
    /// every model.
    public var models: [TrailPlatformSetupModel] {
        guard let ids = selectedSystem?.modelIDs else { return catalog.models }
        let allowed = Set(ids)
        let supported = catalog.models.filter { allowed.contains($0.id) }
        return supported.isEmpty ? catalog.models : supported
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
