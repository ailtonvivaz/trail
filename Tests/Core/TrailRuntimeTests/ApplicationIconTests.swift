import Foundation
import Testing
@testable import TrailRuntime

@Suite("Application icon model and cache")
struct ApplicationIconTests {
    @Test("Available bytes produce a stable content revision")
    func stableRevision() throws {
        let first = try ApplicationIcon(
            applicationID: "com.example.Sample",
            mediaType: "IMAGE/PNG",
            data: Self.png(suffix: 1)
        )
        let same = try ApplicationIcon(
            applicationID: "com.example.Sample",
            mediaType: "image/png",
            data: Self.png(suffix: 1)
        )
        let changed = try ApplicationIcon(
            applicationID: "com.example.Sample",
            mediaType: "image/png",
            data: Self.png(suffix: 2)
        )

        #expect(first.descriptor.availability == .available)
        #expect(first.descriptor.mediaType == "image/png")
        #expect(first.descriptor.byteCount == first.data?.count)
        #expect(first.descriptor.sha256 == first.descriptor.revision)
        #expect(first.descriptor.revision == same.descriptor.revision)
        #expect(first.descriptor.revision != changed.descriptor.revision)
    }

    @Test("Unavailable icons carry a typed reason and no asset metadata")
    func typedUnavailable() throws {
        let icon = try ApplicationIcon(
            applicationID: "com.example.Sample",
            unavailable: .iconNotDeclared
        )

        #expect(icon.descriptor.availability == .unavailable(.iconNotDeclared))
        #expect(icon.descriptor.mediaType == nil)
        #expect(icon.descriptor.byteCount == 0)
        #expect(icon.descriptor.sha256 == nil)
        #expect(icon.descriptor.revision == nil)
        #expect(icon.data == nil)
    }

    @Test("Payload media signature and byte limit fail closed")
    func payloadValidation() throws {
        #expect(throws: TrailError.self) {
            _ = try ApplicationIcon(
                applicationID: "com.example.Sample",
                mediaType: "image/jpeg",
                data: Self.png(suffix: 1)
            )
        }
        #expect(throws: TrailError.self) {
            _ = try ApplicationIcon(
                applicationID: "com.example.Sample",
                mediaType: "image/png",
                data: Data(repeating: 0x89, count: ApplicationIconLimits.maximumPayloadBytes + 1)
            )
        }
    }

    @Test("A source revision change fences the previous cache entry")
    func revisionInvalidation() throws {
        let device = try DeviceID(validating: "ios-simulator:fixture")
        let oldKey = try ApplicationIconCacheKey(
            deviceID: device,
            applicationID: "com.example.Sample",
            sourceRevision: "artifact-1"
        )
        let newKey = try ApplicationIconCacheKey(
            deviceID: device,
            applicationID: "com.example.Sample",
            sourceRevision: "artifact-2"
        )
        let oldIcon = try ApplicationIcon(
            applicationID: oldKey.applicationID,
            mediaType: "image/png",
            data: Self.png(suffix: 1)
        )
        let newIcon = try ApplicationIcon(
            applicationID: newKey.applicationID,
            mediaType: "image/png",
            data: Self.png(suffix: 2)
        )
        var cache = ApplicationIconCache()

        try cache.insert(oldIcon, for: oldKey)
        try cache.insert(newIcon, for: newKey)

        #expect(cache.value(for: oldKey) == nil)
        #expect(cache.value(for: newKey) == newIcon)
        #expect(cache.count == 1)
        #expect(cache.totalPayloadBytes == newIcon.descriptor.byteCount)
    }

    @Test("Cache entry bound evicts the oldest independent identity")
    func boundedEntries() throws {
        let device = try DeviceID(validating: "android-emulator:fixture")
        let firstKey = try ApplicationIconCacheKey(
            deviceID: device,
            applicationID: "com.example.One",
            sourceRevision: "1"
        )
        let secondKey = try ApplicationIconCacheKey(
            deviceID: device,
            applicationID: "com.example.Two",
            sourceRevision: "1"
        )
        let first = try ApplicationIcon(
            applicationID: firstKey.applicationID,
            mediaType: "image/png",
            data: Self.png(suffix: 1)
        )
        let second = try ApplicationIcon(
            applicationID: secondKey.applicationID,
            mediaType: "image/png",
            data: Self.png(suffix: 2)
        )
        var cache = ApplicationIconCache(maximumEntries: 1)

        try cache.insert(first, for: firstKey)
        try cache.insert(second, for: secondKey)

        #expect(cache.value(for: firstKey) == nil)
        #expect(cache.value(for: secondKey) == second)
        #expect(cache.count == 1)
    }

    private static func png(suffix: UInt8) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, suffix])
    }
}
