import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Testing

@Suite("TrailHooks proxy interpose contract")
struct TrailHooksInterposeContractTests {
    @Test("CFNetworkCopySystemProxySettings interpose calls original directly instead of dlsym(RTLD_NEXT)")
    func interposeDoesNotRecurseViaDlsym() throws {
        let source = try String(
            contentsOf: repositoryRoot
                .appendingPathComponent("ios/TrailHooks/TrailHooks.m"),
            encoding: .utf8
        )

        #expect(source.contains("return CFNetworkCopySystemProxySettings();"))
        #expect(!source.contains("dlsym(RTLD_NEXT, \"CFNetworkCopySystemProxySettings\")"))
    }

    @Test("URLSession.shared is covered: its factory is swizzled to a session from the proxied default configuration")
    func sharedSessionIsCovered() throws {
        // iOS 27.2: the shared session goes through neither the interpose nor the configuration
        // factories (measured end to end, and so is the fix).
        let source = try String(
            contentsOf: repositoryRoot
                .appendingPathComponent("ios/TrailHooks/TrailHooks.m"),
            encoding: .utf8
        )
        #expect(source.contains("class_getClassMethod(session, @selector(sharedSession))"))
        #expect(source.contains("sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]"))
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
    }
}
