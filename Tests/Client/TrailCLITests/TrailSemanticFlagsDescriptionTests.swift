import Testing
@testable import TrailCommandLine

@Suite("Trail CLI semantic flags suffix")
struct TrailSemanticFlagsDescriptionTests {
    @Test("Only positive observations are printed, check state named")
    func suffix() {
        #expect(semanticFlagsDescription(heading: nil, checkable: nil, checked: nil) == "")
        #expect(semanticFlagsDescription(heading: false, checkable: false, checked: nil) == "")
        #expect(semanticFlagsDescription(heading: true, checkable: false, checked: nil) == " [heading]")
        #expect(semanticFlagsDescription(heading: false, checkable: true, checked: true) == " [checked]")
        #expect(semanticFlagsDescription(heading: nil, checkable: true, checked: false) == " [unchecked]")
        #expect(semanticFlagsDescription(heading: nil, checkable: true, checked: nil) == " [checkable]")
        #expect(semanticFlagsDescription(heading: true, checkable: true, checked: true) == " [heading checked]")
    }
}
