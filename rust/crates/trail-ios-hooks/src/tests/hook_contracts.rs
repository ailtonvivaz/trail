//! What the daemon relies on in the injected library's sources.

fn source(name: &str) -> String {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../ios/TrailHooks").join(name);
    std::fs::read_to_string(path).unwrap()
}

fn assert_contains(source: &str, fragments: &[&str]) {
    for fragment in fragments {
        assert!(source.contains(fragment), "{fragment}");
    }
}

#[test]
fn qr_availability_follows_the_camera_gate() {
    assert_contains(
        &source("TrailCameraHook.m"),
        &[
            "if (trail_camera_active()) return @[ AVMetadataObjectTypeQRCode ];",
            "return ((NSArray * (*)(id, SEL))gOrigAvailableMetadataObjectTypes)(self, _cmd);",
            "trail_swizzle_instance_method(metadataOutput, @selector(availableMetadataObjectTypes),",
        ],
    );
}

#[test]
fn the_synthetic_photo_exposes_its_resolved_settings() {
    assert_contains(
        &source("TrailCameraHook.m"),
        &[
            "@interface TrailFakeResolvedPhotoSettings : AVCaptureResolvedPhotoSettings",
            "- (AVCaptureResolvedPhotoSettings *)resolvedSettings",
            "resolved.trailUniqueID = [(AVCapturePhotoSettings *)settings uniqueID];",
            "(CMVideoDimensions){(int32_t)CGImageGetWidth(image), (int32_t)CGImageGetHeight(image)}",
            "willCapturePhotoForResolvedSettings:photo.trailResolvedSettings",
            "static void trail_fake_dealloc(__unsafe_unretained id self, SEL _cmd)",
            "trail_seal_fake_subclass([TrailFakeResolvedPhotoSettings class]);",
        ],
    );
}

#[test]
fn the_capture_session_lifecycle_publishes_its_state() {
    assert_contains(
        &source("TrailCameraHook.m"),
        &[
            "@interface TrailCaptureSessionTracker : NSObject",
            "trail_swizzle_instance_method(session, @selector(stopRunning), (IMP)trail_stop_running,",
            "@\"activeSessions\": @(activeSessions)",
            "@\"hasCaptured\": @(hasCaptured)",
            "config[@\"captureStatePath\"]",
        ],
    );
}

#[test]
fn the_proxy_interpose_does_not_recurse() {
    let source = source("TrailHooks.m");
    assert_contains(&source, &["return CFNetworkCopySystemProxySettings();"]);
    assert!(!source.contains("dlsym(RTLD_NEXT, \"CFNetworkCopySystemProxySettings\")"));
}

#[test]
fn the_shared_url_session_is_covered() {
    assert_contains(
        &source("TrailHooks.m"),
        &[
            "class_getClassMethod(session, @selector(sharedSession))",
            "sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]",
        ],
    );
}
