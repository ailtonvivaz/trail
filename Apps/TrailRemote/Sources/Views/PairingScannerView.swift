@preconcurrency import AVFoundation
import OSLog
import SwiftUI
import TrailClient
import UIKit
import VisionKit

/// The camera, reading the pairing QR the Mac shows (Trail › Settings › Remote Access, or
/// `trail remote pair`). The system Camera app opens the same link too.
struct PairingScannerView: View {
    let found: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var torch = Torch()
    @State private var succeeded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                viewport
                if torch.isAvailable {
                    Button {
                        torch.toggle()
                    } label: {
                        Image(systemName: torch.isOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.title2)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("pairing.scanner.torch")
                }
                PairingSteps()
                    .frame(maxWidth: 360)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("pairing.scanner.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
            }
            // Found, not done: the pairing's own success comes when the Mac is paired.
            .remoteHaptic(trigger: succeeded) { _, new in new ? RemoteFeedback.found : nil }
            .onDisappear { torch.turnOff() }
        }
    }

    /// The first read wins: a moment for the check and the haptic, then pairing starts.
    private func read(_ url: URL) {
        guard !succeeded else { return }
        succeeded = true
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            found(url)
            dismiss()
        }
    }

    private var viewport: some View {
        ZStack {
            if let reader = QRReader.available {
                Group {
                    switch reader {
                    case .dataScanner: QRScanner(found: read)
                    case .capture: CaptureQRScanner(found: read)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                GeometryReader { proxy in
                    let side = min(proxy.size.width, proxy.size.height) * 0.62
                    FinderCorners()
                        .stroke(.white, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                        .shadow(color: .black.opacity(0.35), radius: 3)
                        // Only the scale breathes: a repeating animation on a value would also
                        // carry the sheet's slide-in and keep the finder drifting.
                        .phaseAnimator(reduceMotion ? [1.0] : [0.97, 1.03]) { content, scale in
                            content.scaleEffect(scale)
                        } animation: { _ in .easeInOut(duration: 1.2) }
                        .frame(width: side, height: side)
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                }
                .allowsHitTesting(false)
                if succeeded {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 72))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green)
                        .symbolEffect(.bounce, value: reduceMotion ? false : succeeded)
                        .padding(24)
                        .background(.ultraThinMaterial, in: .circle)
                        .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            } else {
                ContentUnavailableView("pairing.scanner.unavailable \(ThisDevice.model)", systemImage: "camera")
            }
        }
        .animation(.smooth, value: succeeded)
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 360)
        .background(.regularMaterial)
        .clipShape(.rect(cornerRadius: 32))
        .overlay {
            RoundedRectangle(cornerRadius: 32).strokeBorder(.separator, lineWidth: 1)
        }
    }
}

/// Where the QR code is on the Mac, in three numbered steps: only here, where the camera is.
private struct PairingSteps: View {
    private let steps: [LocalizedStringResource] = ["pairing.step.open", "pairing.step.show", "pairing.step.scan"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(verbatim: "\(index + 1)")
                        .font(.footnote.weight(.bold).monospacedDigit())
                        .foregroundStyle(.tint)
                        .frame(width: 24, height: 24)
                        .background(.tint.opacity(0.15), in: .circle)
                    Text(step)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Four rounded corner brackets, the finder drawn over the camera.
private struct FinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let arm = min(rect.width, rect.height) * 0.18
        let radius = arm * 0.5
        var path = Path()
        // Top left, then clockwise.
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + arm))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                    tangent2End: CGPoint(x: rect.minX + arm, y: rect.minY), radius: radius)
        path.addLine(to: CGPoint(x: rect.minX + arm, y: rect.minY))
        path.move(to: CGPoint(x: rect.maxX - arm, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                    tangent2End: CGPoint(x: rect.maxX, y: rect.minY + arm), radius: radius)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + arm))
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - arm))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.maxX - arm, y: rect.maxY), radius: radius)
        path.addLine(to: CGPoint(x: rect.maxX - arm, y: rect.maxY))
        path.move(to: CGPoint(x: rect.minX + arm, y: rect.maxY))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.minX, y: rect.maxY - arm), radius: radius)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - arm))
        return path
    }
}

/// The camera's torch. The scanner owns the capture session; the torch is a property of the
/// device, so it is switched on the same `AVCaptureDevice` without a second session.
@MainActor @Observable
private final class Torch {
    private let device = AVCaptureDevice.default(for: .video)
    private(set) var isOn = false

    var isAvailable: Bool { device?.hasTorch == true }

    func toggle() { set(!isOn) }
    func turnOff() { if isOn { set(false) } }

    private func set(_ on: Bool) {
        guard let device, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.torchMode = on ? .on : .off
            isOn = on
        } catch {
            Logger(subsystem: "app.vivaz.trail.remote", category: "pairing")
                .error("Torch did not change: \(String(describing: error), privacy: .public)")
        }
    }
}

private struct QRScanner: UIViewControllerRepresentable {
    let found: (URL) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        // The pairing QR is dense and shown on a screen: `.accurate` reads finer modules, one code
        // at a time, and the guidance tells the person to move back. iPad cameras do not focus
        // closer than about 10 cm, where people tend to hold them: a little zoom lets the code
        // fill the frame from where the camera focuses, and pinching adjusts it.
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .accurate,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        if UIDevice.current.userInterfaceIdiom == .pad {
            scanner.zoomFactor = min(max(Self.padZoom, scanner.minZoomFactor), scanner.maxZoomFactor)
        }
        do {
            try scanner.startScanning()
        } catch {
            // The empty scanner stays up; Cancel leaves.
            Logger(subsystem: "app.vivaz.trail.remote", category: "pairing")
                .error("QR scanner did not start: \(String(describing: error), privacy: .public)")
        }
        return scanner
    }

    /// The iPad's starting zoom for reading a QR on a Mac screen from about 25 cm.
    private static let padZoom = 2.0

    func updateUIViewController(_: DataScannerViewController, context _: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator _: Coordinator) {
        scanner.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let found: (URL) -> Void
        private var done = false

        init(found: @escaping (URL) -> Void) { self.found = found }

        func dataScanner(_: DataScannerViewController, didAdd items: [RecognizedItem], allItems _: [RecognizedItem]) {
            for item in items {
                guard !done, case let .barcode(code) = item,
                      let text = code.payloadStringValue, let url = URL(string: text),
                      TrailPairingLinkFormat.isPairingLink(url)
                else { continue }
                done = true
                found(url)
            }
        }
    }
}

/// Which camera reader this device has. VisionKit's scanner (guidance, highlighting, zoom) where it
/// runs; AVFoundation's own QR reading where it does not but a camera exists, which is also the
/// path Trail's injected Camera covers in the Simulator; none, and the viewport says so.
private enum QRReader {
    case dataScanner
    case capture

    @MainActor
    static var available: QRReader? {
        if DataScannerViewController.isSupported, DataScannerViewController.isAvailable { return .dataScanner }
        if AVCaptureDevice.default(for: .video) != nil { return .capture }
        return nil
    }
}

/// AVFoundation's QR reading (`AVCaptureMetadataOutput`) in the rounded viewport.
private struct CaptureQRScanner: UIViewRepresentable {
    let found: (URL) -> Void

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        let session = context.coordinator.session
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input)
        else {
            Logger(subsystem: "app.vivaz.trail.remote", category: "pairing").error("QR capture has no usable camera")
            return view
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(context.coordinator, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
        }
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        return view
    }

    func updateUIView(_: PreviewView, context _: Context) {}

    static func dismantleUIView(_: PreviewView, coordinator: Coordinator) {
        let session = coordinator.session
        DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class PreviewView: UIView {
        override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let found: (URL) -> Void
        private var done = false

        init(found: @escaping (URL) -> Void) { self.found = found }

        func metadataOutput(_: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from _: AVCaptureConnection) {
            for object in objects {
                guard !done, let code = object as? AVMetadataMachineReadableCodeObject,
                      let text = code.stringValue, let url = URL(string: text),
                      TrailPairingLinkFormat.isPairingLink(url)
                else { continue }
                done = true
                found(url)
            }
        }
    }
}
