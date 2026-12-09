import AppKit
import SwiftUI

/// The whole frame the app receives (the sensor, not only the part a full-screen preview shows),
/// fitted into the preview card. Geometry and origin stay out of the tab: the picture is the
/// information.
struct CameraPreviewView: View {
    let preview: DesktopCameraPreview

    var body: some View {
        if let image = NSImage(data: preview.data) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.medium)
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(Text("camera.preview.image"))
        } else {
            VStack(spacing: 8) {
                Image(systemName: "photo.badge.exclamationmark").font(.title)
                    .accessibilityHidden(true)
                Text("camera.preview.decode_failed").font(.callout)
            }
            .foregroundStyle(.white.opacity(0.7))
        }
    }
}
