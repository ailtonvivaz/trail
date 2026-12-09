/// What `app install --launch` returns: the install receipt and, because the app was launched
/// right after, the launch receipt (the legacy `trail open`).
public struct ApplicationInstallLaunchResult: Codable, Sendable, Hashable {
    public let install: ApplicationOperationReceipt
    public let launch: ApplicationOperationReceipt

    public init(install: ApplicationOperationReceipt, launch: ApplicationOperationReceipt) {
        self.install = install
        self.launch = launch
    }
}

/// The one composition of install then launch, used by every surface (CLI and MCP) with its own
/// install and launch calls, so the rule lives here and not in each consumer.
public enum ApplicationInstallLaunch {
    /// Installs, then launches the application the install reported. A launch that needs an
    /// identifier the install did not report fails loudly instead of launching "whatever is
    /// selected", which could be a different app.
    public static func perform(
        install: () async throws -> ApplicationOperationReceipt,
        launch: (String) async throws -> ApplicationOperationReceipt
    ) async throws -> ApplicationInstallLaunchResult {
        let installed = try await install()
        guard let applicationID = installed.applicationID else {
            throw TrailClientError(
                code: .internal,
                message: "The install finished but did not report the application identifier, so "
                    + "it was not launched. Launch it by identifier with app launch.",
                correlationID: installed.metadata.correlationID
            )
        }
        return ApplicationInstallLaunchResult(
            install: installed,
            launch: try await launch(applicationID)
        )
    }
}
