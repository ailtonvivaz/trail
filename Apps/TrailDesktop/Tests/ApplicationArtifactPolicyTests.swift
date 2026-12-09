import Foundation
import Testing
import UniformTypeIdentifiers
@testable import TrailDesktop

@Suite("Application artifact policy")
struct ApplicationArtifactPolicyTests {
    @Test("The selection contains exactly one artifact")
    func requiresOneArtifact() throws {
        let emptyError = #expect(throws: ApplicationArtifactPolicyError.self) {
            try ApplicationArtifactPolicy.resolve([], for: .iOS)
        }
        guard case let .invalidSelectionCount(count) = emptyError else { return }
        #expect(count == 0)

        let candidates = [URL(fileURLWithPath: "/tmp/One.app"), URL(fileURLWithPath: "/tmp/Two.app")]
        let multipleError = #expect(throws: ApplicationArtifactPolicyError.self) {
            try ApplicationArtifactPolicy.resolve(candidates, for: .iOS)
        }
        guard case let .invalidSelectionCount(count) = multipleError else { return }
        #expect(count == 2)
    }

    @Test("iOS accepts an app directory")
    func acceptsIOSAppDirectory() throws {
        try withTemporaryDirectory { directory in
            let application = directory.appendingPathComponent("Sample.APP", isDirectory: true)
            try FileManager.default.createDirectory(at: application, withIntermediateDirectories: false)

            let result = try ApplicationArtifactPolicy.resolve([application], for: .iOS)

            #expect(result == application.standardizedFileURL)
        }
    }

    @Test("iOS rejects an app-shaped regular file")
    func rejectsIOSRegularFile() throws {
        try withTemporaryDirectory { directory in
            let application = directory.appendingPathComponent("Sample.app")
            try Data().write(to: application)

            let caughtError = #expect(throws: ApplicationArtifactPolicyError.self) {
                try ApplicationArtifactPolicy.resolve([application], for: .iOS)
            }
            let error = try #require(caughtError)

            guard case .expectedDirectory = error else { return }
            #expect(error.localizationKey.key == "application.install.error.expected_app_bundle")
        }
    }

    @Test("iOS accepts a regular IPA file and rejects an IPA-shaped directory")
    func acceptsIOSArchive() throws {
        try withTemporaryDirectory { directory in
            let archive = directory.appendingPathComponent("Sample.IPA")
            try Data([0x50, 0x4B]).write(to: archive)
            let folder = directory.appendingPathComponent("Folder.ipa", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

            #expect(try ApplicationArtifactPolicy.resolve([archive], for: .iOS) == archive.standardizedFileURL)
            let error = #expect(throws: ApplicationArtifactPolicyError.self) {
                try ApplicationArtifactPolicy.resolve([folder], for: .iOS)
            }
            guard case .expectedRegularFile = error else {
                Issue.record("Expected a regular-file rejection, got \(String(describing: error))")
                return
            }
            #expect(error?.localizationKey.key == "application.install.error.expected_ipa_file")
        }
    }

    @Test("The picker offers each platform's artifact types")
    func pickerContentTypes() {
        #expect(ApplicationArtifactPolicy.contentTypes(for: .iOS).contains(.applicationBundle))
        #expect(ApplicationArtifactPolicy.contentTypes(for: .iOS).contains { $0.preferredFilenameExtension == "ipa" })
        #expect(ApplicationArtifactPolicy.displayExtensions(for: .iOS) == ".app, .ipa")
        #expect(ApplicationArtifactPolicy.displayExtensions(for: .android) == ".apk")
    }

    @Test("Android accepts a regular APK file")
    func acceptsAndroidAPKFile() throws {
        try withTemporaryDirectory { directory in
            let application = directory.appendingPathComponent("Sample.APK")
            try Data([0x01]).write(to: application)

            let result = try ApplicationArtifactPolicy.resolve([application], for: .android)

            #expect(result == application.standardizedFileURL)
        }
    }

    @Test("Android rejects an APK-shaped directory")
    func rejectsAndroidDirectory() throws {
        try withTemporaryDirectory { directory in
            let application = directory.appendingPathComponent("Sample.apk", isDirectory: true)
            try FileManager.default.createDirectory(at: application, withIntermediateDirectories: false)

            let caughtError = #expect(throws: ApplicationArtifactPolicyError.self) {
                try ApplicationArtifactPolicy.resolve([application], for: .android)
            }
            let error = try #require(caughtError)

            guard case .expectedRegularFile = error else { return }
            #expect(error.localizationKey.key == "application.install.error.expected_apk_file")
        }
    }

    @Test("Each platform rejects the other artifact extension")
    func rejectsUnsupportedExtensions() throws {
        try withTemporaryDirectory { directory in
            let apk = directory.appendingPathComponent("Sample.apk")
            try Data([0x01]).write(to: apk)
            let app = directory.appendingPathComponent("Sample.app", isDirectory: true)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)

            let iosError = #expect(throws: ApplicationArtifactPolicyError.self) {
                try ApplicationArtifactPolicy.resolve([apk], for: .iOS)
            }
            let androidError = #expect(throws: ApplicationArtifactPolicyError.self) {
                try ApplicationArtifactPolicy.resolve([app], for: .android)
            }

            guard case let .unsupportedExtension(_, expectedIOSExtension) = iosError,
                  case let .unsupportedExtension(_, expectedAndroidExtension) = androidError
            else { return }
            #expect(expectedIOSExtension == "app, ipa")
            #expect(expectedAndroidExtension == "apk")
        }
    }

    private func withTemporaryDirectory(
        _ operation: (URL) throws -> Void
    ) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try operation(directory)
    }
}
