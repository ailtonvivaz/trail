import TrailAPITypes
extension GeneratedModelMapper {
    static func applicationList(
        _ source: Components.Schemas.ApplicationListResponse
    ) throws -> ApplicationList {
        ApplicationList(
            applications: source.applications.map(installedApplication),
            selectedApplicationID: source.selectedApplicationId,
            metadata: try metadata(source.metadata)
        )
    }

    static func installedApplication(
        _ source: Components.Schemas.InstalledApplication
    ) -> InstalledApplication {
        InstalledApplication(
            applicationID: source.applicationId,
            name: source.name,
            isSystem: source.system,
            bundlePath: source.bundlePath,
            version: source.version,
            build: source.build
        )
    }

    static func applicationDetails(
        _ source: Components.Schemas.ApplicationDetailsResponse
    ) throws -> ApplicationDetails {
        ApplicationDetails(
            application: installedApplication(source.application),
            installedAt: source.installedAt,
            updatedAt: source.updatedAt,
            minimumOSVersion: source.minimumOsVersion,
            targetSDKVersion: source.targetSdkVersion,
            compileSDKVersion: source.compileSdkVersion,
            xcodeVersion: source.xcodeVersion,
            xcodeBuild: source.xcodeBuild,
            buildType: source.buildType.flatMap { ApplicationBuildType(rawValue: $0.rawValue) },
            pushUnavailableReason: source.pushUnavailableReason,
            urlSchemes: source.urlSchemes,
            linkDomains: source.linkDomains,
            bundleSizeBytes: source.bundleSizeBytes,
            dataSizeBytes: source.dataSizeBytes,
            dataContainerPath: source.dataContainerPath,
            dataAccess: source.dataAccess.flatMap { ApplicationDataAccess(rawValue: $0.rawValue) },
            distribution: source.distribution.flatMap { ApplicationDistribution(rawValue: $0.rawValue) },
            metadata: try metadata(source.metadata)
        )
    }

    static func applicationExport(
        _ source: Components.Schemas.ApplicationExportResponse
    ) throws -> ApplicationExport {
        ApplicationExport(
            applicationID: source.applicationId,
            files: source.files,
            metadata: try metadata(source.metadata)
        )
    }

    static func applicationOperation(
        _ source: Components.Schemas.ApplicationOperationResponse
    ) throws -> ApplicationOperationReceipt {
        guard let generation = UInt64(exactly: source.generation),
              let sequence = UInt64(exactly: source.sequence)
        else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "Application operation counters are outside their public range."
            )
        }
        return ApplicationOperationReceipt(
            operation: applicationOperation(source.operation),
            deviceID: source.deviceId,
            applicationID: source.applicationId,
            selectedApplicationID: source.selectedApplicationId,
            sessionID: source.sessionId,
            generation: generation,
            sequence: sequence,
            metadata: try metadata(source.metadata)
        )
    }

    private static func applicationOperation(
        _ source: Components.Schemas.ApplicationOperation
    ) -> ApplicationOperation {
        switch source {
        case .select: .select
        case .install: .install
        case .uninstall: .uninstall
        case .launch: .launch
        case .activate: .activate
        case .terminate: .terminate
        case .reset: .reset
        case .clearData: .clearData
        case .openUrl: .openURL
        }
    }
}
