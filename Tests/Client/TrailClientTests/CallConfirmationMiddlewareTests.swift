import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import TrailClient

@Suite("Call confirmation middleware")
struct CallConfirmationMiddlewareTests {
    private static let header = HTTPField.Name("Trail-Confirm")!

    private func sentHeader(inside confirmed: Bool?) async throws -> String? {
        let request = HTTPRequest(method: .post, scheme: nil, authority: nil, path: "/v0/anything")
        let baseURL = try #require(URL(string: "http://127.0.0.1:1"))
        let intercept: @Sendable () async throws -> String? = {
            let box = HeaderBox()
            _ = try await CallConfirmationMiddleware().intercept(
                request,
                body: nil,
                baseURL: baseURL,
                operationID: "test"
            ) { forwarded, _, _ in
                box.value = forwarded.headerFields[Self.header]
                return (HTTPResponse(status: .ok), nil)
            }
            return box.value
        }
        guard let confirmed else { return try await intercept() }
        return try await TrailCallConfirmation.$isConfirmed.withValue(confirmed) { try await intercept() }
    }

    @Test("Adds Trail-Confirm: true only inside withValue(true)")
    func addsHeaderOnlyWhenConfirmed() async throws {
        #expect(try await sentHeader(inside: nil) == nil)
        #expect(try await sentHeader(inside: true) == "true")
        #expect(try await sentHeader(inside: false) == nil)
        // Left the scope: nothing leaks to the next call.
        #expect(try await sentHeader(inside: nil) == nil)
    }
}

private final class HeaderBox: @unchecked Sendable {
    var value: String?
}
