import Foundation
import Testing
import TrailClient
@testable import TrailAppUI

@Suite("New device form")
struct NewDeviceFormTests {
    private let catalog = TrailPlatformSetupCatalog(
        models: [
            .init(id: "pro", name: "iPhone 18 Pro"),
            .init(id: "air", name: "iPhone Air"),
            .init(id: "old", name: "iPhone 12"),
        ],
        systems: [
            .init(version: "27.2", build: "A", installed: true, modelIDs: ["pro", "air"]),
            .init(version: "16.4", build: "B", installed: false, modelIDs: ["air", "old"]),
            .init(version: "15.0", build: "C", installed: false, modelIDs: nil),
        ]
    )

    @Test("the first installed system and its first model are chosen, and the name is the model's")
    func defaults() {
        let form = NewDeviceForm(catalog: catalog)
        #expect(form.systemID == "27.2")
        #expect(form.model == "pro")
        #expect(form.name == "iPhone 18 Pro")
    }

    @Test("a system lists only the models it runs; no list means every model")
    func filtersModels() {
        var form = NewDeviceForm(catalog: catalog)
        #expect(form.models.map(\.id) == ["pro", "air"])
        form.selectSystem("16.4")
        #expect(form.models.map(\.id) == ["air", "old"])
        form.selectSystem("15.0")
        #expect(form.models.map(\.id) == ["pro", "air", "old"])
    }

    @Test("a model the new system runs stays chosen; else the first one it runs")
    func modelAcrossSystems() {
        var form = NewDeviceForm(catalog: catalog)
        form.selectModel("air")
        form.selectSystem("16.4")
        #expect(form.model == "air")
        form.selectModel("old")
        form.selectSystem("27.2")
        #expect(form.model == "pro")
        #expect(form.name == "iPhone 18 Pro")
    }

    @Test("the name follows the model until the person writes their own")
    func nameFollowsModel() {
        var form = NewDeviceForm(catalog: catalog)
        form.selectModel("air")
        #expect(form.name == "iPhone Air")
    }

    @Test("a text field writing the text it already shows does not freeze the name")
    func sameTextWriteIsNotAnEdit() {
        var form = NewDeviceForm(catalog: catalog)
        form.writeName("iPhone 18 Pro")
        form.selectModel("air")
        #expect(form.name == "iPhone Air")
    }

    @Test("a name the person wrote stays when the model changes")
    func customNameStays() {
        var form = NewDeviceForm(catalog: catalog)
        form.writeName("Checkout QA")
        form.selectModel("air")
        form.selectSystem("16.4")
        #expect(form.name == "Checkout QA")
    }

    @Test("typing the model's own name back, or clearing the field, hands the name back to the model")
    func nameReturnsToModel() {
        var form = NewDeviceForm(catalog: catalog)
        form.writeName("Checkout QA")
        form.writeName("iPhone 18 Pro")
        form.selectModel("air")
        #expect(form.name == "iPhone Air")
        form.writeName("Mine")
        form.writeName("")
        form.selectModel("pro")
        #expect(form.name == "iPhone 18 Pro")
    }

    @Test("without a catalog the form is empty")
    func noCatalog() {
        let form = NewDeviceForm(catalog: nil)
        #expect(form.systemID.isEmpty && form.model.isEmpty && form.name.isEmpty && form.models.isEmpty)
    }

    @Test("a catalog that arrives after the sheet opened fills the form")
    func catalogArrivesLater() {
        var form = NewDeviceForm(catalog: nil)
        form.update(catalog: catalog)
        #expect(form.systemID == "27.2" && form.model == "pro" && form.name == "iPhone 18 Pro")
    }

    @Test("an update keeps the choices the new catalog still has")
    func updateKeepsChoices() {
        var form = NewDeviceForm(catalog: catalog)
        form.selectSystem("16.4")
        form.selectModel("old")
        form.writeName("Mine")
        var installed = catalog
        installed.systems[1].installed = true
        form.update(catalog: installed)
        #expect(form.systemID == "16.4" && form.model == "old" && form.name == "Mine")
        #expect(form.selectedSystem?.installed == true)
    }

    @Test("the system list encodes modelIds, the contract's key")
    func wireKey() throws {
        let data = try JSONEncoder().encode(catalog.systems[0])
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"modelIds\""))
    }
}
