import AppKit
import Foundation
import Testing
import TrailMedia

@Suite("Fold 3D shell color")
struct FoldShellColorTests {
    @Test("The device's finish follows the Mac's appearance, as in Device Hub")
    func followsAppearance() throws {
        let dark = try #require(NSAppearance(named: .darkAqua))
        let light = try #require(NSAppearance(named: .aqua))
        #expect(FoldShellColor(dark) == .dark)
        #expect(FoldShellColor(light) == .light)
    }

    @Test("The layer references the model in place and selects the color variant")
    func layerSelectsVariant() throws {
        let model = URL(fileURLWithPath: "/Applications/Xcode.app/Contents/SharedFrameworks/V68.usdz")
        let layer = try FoldShellColor.dark.layer(over: model)
        let text = try String(contentsOf: layer, encoding: .utf8)
        #expect(layer.lastPathComponent == "V68-Dark.usda")
        #expect(text.contains("prepend references = @\(model.path)@"))
        #expect(text.contains("string color = \"Dark\""))
    }
}
