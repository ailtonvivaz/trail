import Testing
import TrailTools
import TrailAPITypes

@Suite("Daemon performance note wire")
struct DaemonPerformanceNoteWireTests {
    @Test("Every note code of the tools has a wire code with the same raw value, and an English text")
    func noteCodesMatchTheContract() {
        let wire = Set(Components.Schemas.PerformanceNoteCode.allCases.map(\.rawValue))
        #expect(Set(PerformanceNote.allCases.map(\.rawValue)) == wire)
        for note in PerformanceNote.allCases {
            #expect(!note.text.isEmpty)
        }
    }
}
