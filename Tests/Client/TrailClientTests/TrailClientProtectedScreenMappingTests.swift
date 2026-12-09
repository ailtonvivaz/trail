import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient protected screen mapping")
struct TrailClientProtectedScreenMappingTests {
    @Test("Each kind maps with its own fields")
    func kinds() throws {
        #expect(try GeneratedModelMapper.protectedScreen(.init(kind: .lockScreen, credential: .pin))
            == ProtectedScreen(kind: .lockScreen, credential: .pin))
        #expect(try GeneratedModelMapper.protectedScreen(.init(kind: .lockScreen))
            == ProtectedScreen(kind: .lockScreen))
        #expect(try GeneratedModelMapper.protectedScreen(.init(kind: .biometricPrompt, packageName: "com.app"))
            == ProtectedScreen(kind: .biometricPrompt, packageName: "com.app"))
        #expect(try GeneratedModelMapper.protectedScreen(.init(kind: .application, packageName: "com.bank"))
            == ProtectedScreen(kind: .application, packageName: "com.bank"))
    }

    @Test("A credential off the lock screen, or a package on it, is invalid output")
    func invalidCombinations() {
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.protectedScreen(.init(kind: .application, credential: .pin, packageName: "a"))
        }
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.protectedScreen(.init(kind: .lockScreen, packageName: "com.android.systemui"))
        }
    }

    @Test("An absent protectedScreen decodes as nothing protected")
    func absent() throws {
        let json = Data("""
        {"deviceId":"android-emulator:Pixel","sessionId":"s","generation":1,
        "metadata":{"protocolVersion":{"major":0,"minor":1},"correlationId":"c"}}
        """.utf8)
        let result = try GeneratedModelMapper.protectedScreenResult(JSONDecoder().decode(
            Components.Schemas.ProtectedScreenResponse.self,
            from: json
        ))
        #expect(result.protectedScreen == nil)
        #expect(result.deviceID == "android-emulator:Pixel")
        // A daemon below 1.52 does not say: read as hidden, the notice behaviour it had.
        #expect(result.captureShowsProtectedScreens == false)
    }

    @Test("captureShowsProtectedScreens comes through with the screen it applies to")
    func captureShows() throws {
        let json = Data("""
        {"deviceId":"android-emulator:Pixel","sessionId":"s","generation":1,
        "protectedScreen":{"kind":"lockScreen","credential":"pin","keyboardShown":false},
        "captureShowsProtectedScreens":true,
        "metadata":{"protocolVersion":{"major":0,"minor":1},"correlationId":"c"}}
        """.utf8)
        let result = try GeneratedModelMapper.protectedScreenResult(JSONDecoder().decode(
            Components.Schemas.ProtectedScreenResponse.self,
            from: json
        ))
        #expect(result.protectedScreen == ProtectedScreen(kind: .lockScreen, credential: .pin))
        #expect(result.captureShowsProtectedScreens)
    }
}
