#if !os(macOS)
    import Foundation

    // Linux and Windows have no quarantine or code signature to deal with.
    extension AndroidPackageInstaller {
        func prepareExtractedPackageForHost(_ folder: URL) async {}

        func checkInstalledPackageOnHost(path: String, destination: URL) async {}
    }
#endif
