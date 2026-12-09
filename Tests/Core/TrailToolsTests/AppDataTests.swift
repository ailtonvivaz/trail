import Testing
import TrailRuntime
@testable import TrailTools

struct AppDataTests {
    @Test("App Data rejects paths outside the application container")
    func rejectsUnsafeSourcePaths() {
        for source in ["/tmp/data", "../data", "Library/../data", "Library//data", "."] {
            #expect(throws: TrailError.self) {
                _ = try AppDataReadContentRequest(
                    applicationID: "com.example.App",
                    sourceID: source
                )
            }
        }
    }

    @Test("App Data enforces pagination bounds")
    func enforcesPaginationBounds() {
        #expect(throws: TrailError.self) {
            _ = try AppDataReadTableRequest(
                applicationID: "com.example.App",
                sourceID: "Library/data.sqlite",
                table: "items",
                offset: -1
            )
        }
        #expect(throws: TrailError.self) {
            _ = try AppDataReadTableRequest(
                applicationID: "com.example.App",
                sourceID: "Library/data.sqlite",
                table: "items",
                limit: AppDataLimits.maximumPageLimit + 1
            )
        }
    }
}
