struct DaemonRequestSecurityPolicy: Sendable {
    enum Rejection: Error, Sendable, Equatable {
        case forbiddenHost
        case forbiddenOrigin
        case unauthenticated
    }

    let expectedHost: String
    let bearerToken: DaemonBearerToken

    init(expectedHost: String, bearerToken: DaemonBearerToken) {
        self.expectedHost = expectedHost
        self.bearerToken = bearerToken
    }

    func validate(host: String?, origin: String?, authorization: String?) throws {
        guard host == expectedHost else {
            throw Rejection.forbiddenHost
        }
        guard origin == nil else {
            throw Rejection.forbiddenOrigin
        }
        guard let authorization,
              authorization.hasPrefix("Bearer "),
              bearerToken.matches(candidate: String(authorization.dropFirst("Bearer ".count)))
        else {
            throw Rejection.unauthenticated
        }
    }
}
