import Foundation
import Testing

@Suite("Trail Camera metadata hook contract")
struct TrailCameraHookContractTests {
    @Test("QR availability follows the Trail camera gate and preserves AVFoundation otherwise")
    func qrAvailabilityIsScopedToActiveTrailCamera() throws {
        let source = try String(
            contentsOf: repositoryRoot
                .appendingPathComponent("ios/TrailHooks/TrailCameraHook.m"),
            encoding: .utf8
        )

        #expect(
            source.contains(
                "if (trail_camera_active()) return @[ AVMetadataObjectTypeQRCode ];"
            )
        )
        #expect(
            source.contains(
                "return ((NSArray * (*)(id, SEL))gOrigAvailableMetadataObjectTypes)(self, _cmd);"
            )
        )
        #expect(
            source.contains(
                "trail_swizzle_instance_method(metadataOutput, @selector(availableMetadataObjectTypes),"
            )
        )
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

@Suite("Trail Camera photo hook contract")
struct TrailCameraPhotoHookContractTests {
    @Test("synthetic photo exposes resolved dimensions and request identity")
    func syntheticPhotoExposesResolvedSettings() throws {
        let source = try String(
            contentsOf: repositoryRoot
                .appendingPathComponent("ios/TrailHooks/TrailCameraHook.m"),
            encoding: .utf8
        )

        #expect(
            source.contains(
                "@interface TrailFakeResolvedPhotoSettings : AVCaptureResolvedPhotoSettings"
            )
        )
        #expect(source.contains("- (AVCaptureResolvedPhotoSettings *)resolvedSettings"))
        #expect(
            source.contains(
                "resolved.trailUniqueID = [(AVCapturePhotoSettings *)settings uniqueID];"
            )
        )
        #expect(
            source.contains(
                "(CMVideoDimensions){(int32_t)CGImageGetWidth(image), (int32_t)CGImageGetHeight(image)}"
            )
        )
        #expect(
            source.contains(
                "willCapturePhotoForResolvedSettings:photo.trailResolvedSettings"
            )
        )
        #expect(
            source.contains(
                "static void trail_fake_dealloc(__unsafe_unretained id self, SEL _cmd)"
            )
        )
        #expect(
            source.contains(
                "trail_seal_fake_subclass([TrailFakeResolvedPhotoSettings class]);"
            )
        )
    }

    @Test("capture session lifecycle swizzles stopRunning and publishes activeSessions to captureStatePath")
    func captureSessionLifecyclePublishesCaptureState() throws {
        let source = try String(
            contentsOf: repositoryRoot
                .appendingPathComponent("ios/TrailHooks/TrailCameraHook.m"),
            encoding: .utf8
        )

        #expect(source.contains("@interface TrailCaptureSessionTracker : NSObject"))
        #expect(source.contains("trail_swizzle_instance_method(session, @selector(stopRunning), (IMP)trail_stop_running,"))
        #expect(source.contains("@\"activeSessions\": @(activeSessions)"))
        #expect(source.contains("@\"hasCaptured\": @(hasCaptured)"))
        #expect(source.contains("config[@\"captureStatePath\"]"))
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
