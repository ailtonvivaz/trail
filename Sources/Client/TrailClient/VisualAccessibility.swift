import Foundation

/// How a person with a vision difference sees the screen. The Desktop applies it to the
/// mirror; the CLI and MCP apply it to a screenshot.
public enum VisualAccessibilityMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case normal
    case blurred
    case protan
    case deutan
    case tritan
    case grayscale

    public var id: Self { self }

    public var isColorVisionSimulation: Bool {
        switch self {
        case .protan, .deutan, .tritan: true
        case .normal, .blurred, .grayscale: false
        }
    }
}

/// Color severity or blur intensity, 0 through 10.
public struct VisualAccessibilityLevel: RawRepresentable, Hashable, Comparable, Sendable {
    public static let validRange = 0...10

    public let rawValue: Int

    public init?(rawValue: Int) {
        guard Self.validRange.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static let zero = Self(rawValue: 0)!
    public static let five = Self(rawValue: 5)!
    public static let ten = Self(rawValue: 10)!
}

public struct LinearRGBMatrix3x3: Equatable, Sendable {
    public let values: [Double]

    public init(_ values: [Double]) {
        precondition(values.count == 9, "A 3x3 color matrix must contain exactly nine values.")
        self.values = values
    }

    public static let identity = Self([
        1, 0, 0,
        0, 1, 0,
        0, 0, 1,
    ])

    public static let grayscale = Self([
        0.2126, 0.7152, 0.0722,
        0.2126, 0.7152, 0.0722,
        0.2126, 0.7152, 0.0722,
    ])

    public func applying(to color: (red: Double, green: Double, blue: Double)) -> (
        red: Double,
        green: Double,
        blue: Double
    ) {
        (
            values[0] * color.red + values[1] * color.green + values[2] * color.blue,
            values[3] * color.red + values[4] * color.green + values[5] * color.blue,
            values[6] * color.red + values[7] * color.green + values[8] * color.blue
        )
    }
}

public enum VisualAccessibilityEffect: Equatable, Sendable {
    case none
    case colorMatrix(LinearRGBMatrix3x3)
    /// Standard deviation in points.
    case gaussianBlur(standardDeviation: Double)
}

public struct VisualAccessibilitySimulation: Equatable, Sendable {
    public static let maximumBlurStandardDeviation = 5.0

    public var mode: VisualAccessibilityMode
    public var colorSeverity: VisualAccessibilityLevel
    public var blurIntensity: VisualAccessibilityLevel

    public init(
        mode: VisualAccessibilityMode,
        colorSeverity: VisualAccessibilityLevel = .ten,
        blurIntensity: VisualAccessibilityLevel = .five
    ) {
        self.mode = mode
        self.colorSeverity = colorSeverity
        self.blurIntensity = blurIntensity
    }

    /// One level for the mode at hand: severity for color vision, intensity for blur.
    public init(mode: VisualAccessibilityMode, level: VisualAccessibilityLevel?) {
        self.init(
            mode: mode,
            colorSeverity: mode.isColorVisionSimulation ? level ?? .ten : .ten,
            blurIntensity: mode == .blurred ? level ?? .five : .five
        )
    }

    public func resolvedEffect() -> VisualAccessibilityEffect {
        switch mode {
        case .normal:
            return .none
        case .blurred:
            guard blurIntensity != .zero else { return .none }
            return .gaussianBlur(
                standardDeviation: Double(blurIntensity.rawValue) / 10
                    * Self.maximumBlurStandardDeviation
            )
        case .protan, .deutan, .tritan:
            guard colorSeverity != .zero else { return .none }
            return .colorMatrix(
                VisualAccessibilityColorMatrices.matrix(for: mode, level: colorSeverity)
            )
        case .grayscale:
            return .colorMatrix(.grayscale)
        }
    }
}

#if canImport(CoreImage)
import CoreImage
import ImageIO
import UniformTypeIdentifiers

extension ScreenCapture {
    /// The screenshot as a person with this vision difference sees it.
    public func png(simulating simulation: VisualAccessibilitySimulation) throws -> Data {
        try simulation.resolvedEffect().applying(toPNG: png, pixelsPerPoint: geometry.scale)
    }
}

extension VisualAccessibilityEffect {
    /// The minimal Core Image chain: blur, or a color matrix in linear RGB.
    public func coreImageFilters(pixelsPerPoint: Double = 1) -> [CIFilter] {
        switch self {
        case .none:
            return []
        case let .gaussianBlur(standardDeviation):
            guard let filter = CIFilter(name: "CIGaussianBlur") else { return [] }
            filter.setValue(standardDeviation * pixelsPerPoint, forKey: kCIInputRadiusKey)
            return [filter]
        case let .colorMatrix(matrix):
            guard
                let linearize = CIFilter(name: "CISRGBToneCurveToLinear"),
                let colorMatrix = CIFilter(name: "CIColorMatrix"),
                let encodeSRGB = CIFilter(name: "CILinearToSRGBToneCurve")
            else { return [] }

            let values = matrix.values
            colorMatrix.setValue(
                CIVector(x: values[0], y: values[1], z: values[2], w: 0),
                forKey: "inputRVector"
            )
            colorMatrix.setValue(
                CIVector(x: values[3], y: values[4], z: values[5], w: 0),
                forKey: "inputGVector"
            )
            colorMatrix.setValue(
                CIVector(x: values[6], y: values[7], z: values[8], w: 0),
                forKey: "inputBVector"
            )
            colorMatrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            colorMatrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")
            return [linearize, colorMatrix, encodeSRGB]
        }
    }

    /// A PNG as this effect shows it. Blur clamps at the edges, as the mirror does, so the
    /// image keeps its size and opaque border.
    public func applying(toPNG png: Data, pixelsPerPoint: Double = 1) throws -> Data {
        let filters = coreImageFilters(pixelsPerPoint: pixelsPerPoint)
        guard !filters.isEmpty else { return png }
        guard let source = CIImage(data: png) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The screenshot is not a readable image.",
                details: [.init(key: "field", value: "png")]
            )
        }
        var image = source.clampedToExtent()
        for filter in filters {
            filter.setValue(image, forKey: kCIInputImageKey)
            guard let output = filter.outputImage else {
                throw renderFailure()
            }
            image = output
        }
        let context = CIContext()
        guard
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let cgImage = context.createCGImage(
                image.cropped(to: source.extent),
                from: source.extent,
                format: .RGBA8,
                colorSpace: colorSpace
            )
        else { throw renderFailure() }
        let output = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                output,
                UTType.png.identifier as CFString,
                1,
                nil
            )
        else { throw renderFailure() }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { throw renderFailure() }
        return output as Data
    }

    private func renderFailure() -> TrailClientError {
        TrailClientError(code: .internal, message: "The vision simulation could not be rendered.")
    }
}
#endif

private enum VisualAccessibilityColorMatrices {
    static func matrix(
        for mode: VisualAccessibilityMode,
        level: VisualAccessibilityLevel
    ) -> LinearRGBMatrix3x3 {
        switch mode {
        case .protan: protan[level.rawValue]
        case .deutan: deutan[level.rawValue]
        case .tritan: tritan[level.rawValue]
        case .normal, .blurred, .grayscale: .identity
        }
    }

    // Machado (2010), indexed by severity 0...10. These are the same linear-RGB
    // coefficients used by the canonical Trail web implementation.
    private static let protan = matrices([
        [1, 0, 0, 0, 1, 0, 0, 0, 1],
        [0.856167, 0.182038, -0.038205, 0.029342, 0.955115, 0.015544, -0.00288, -0.001563, 1.004443],
        [0.734766, 0.334872, -0.069637, 0.05184, 0.919198, 0.028963, -0.004928, -0.004209, 1.009137],
        [0.630323, 0.465641, -0.095964, 0.069181, 0.890046, 0.040773, -0.006308, -0.007724, 1.014032],
        [0.539009, 0.579343, -0.118352, 0.082546, 0.866121, 0.051332, -0.007136, -0.011959, 1.019095],
        [0.458064, 0.679578, -0.137642, 0.092785, 0.846313, 0.060902, -0.007494, -0.016807, 1.024301],
        [0.38545, 0.769005, -0.154455, 0.100526, 0.829802, 0.069673, -0.007442, -0.02219, 1.029632],
        [0.319627, 0.849633, -0.169261, 0.106241, 0.815969, 0.07779, -0.007025, -0.028051, 1.035076],
        [0.259411, 0.923008, -0.18242, 0.110296, 0.80434, 0.085364, -0.006276, -0.034346, 1.040622],
        [0.203876, 0.990338, -0.194214, 0.112975, 0.794542, 0.092483, -0.005222, -0.041043, 1.046265],
        [0.152286, 1.052583, -0.204868, 0.114503, 0.786281, 0.099216, -0.003882, -0.048116, 1.051998],
    ])

    private static let deutan = matrices([
        [1, 0, 0, 0, 1, 0, 0, 0, 1],
        [0.866435, 0.177704, -0.044139, 0.049567, 0.939063, 0.01137, -0.003453, 0.007233, 0.99622],
        [0.760729, 0.319078, -0.079807, 0.090568, 0.889315, 0.020117, -0.006027, 0.013325, 0.992702],
        [0.675425, 0.43385, -0.109275, 0.125303, 0.847755, 0.026942, -0.00795, 0.018572, 0.989378],
        [0.605511, 0.52856, -0.134071, 0.155318, 0.812366, 0.032316, -0.009376, 0.023176, 0.9862],
        [0.547494, 0.607765, -0.155259, 0.181692, 0.781742, 0.036566, -0.01041, 0.027275, 0.983136],
        [0.498864, 0.674741, -0.173604, 0.205199, 0.754872, 0.039929, -0.011131, 0.030969, 0.980162],
        [0.457771, 0.731899, -0.18967, 0.226409, 0.731012, 0.042579, -0.011595, 0.034333, 0.977261],
        [0.422823, 0.781057, -0.203881, 0.245752, 0.709602, 0.044646, -0.011843, 0.037423, 0.974421],
        [0.392952, 0.82361, -0.216562, 0.263559, 0.69021, 0.046232, -0.01191, 0.040281, 0.97163],
        [0.367322, 0.860646, -0.227968, 0.280085, 0.672501, 0.047413, -0.01182, 0.04294, 0.968881],
    ])

    private static let tritan = matrices([
        [1, 0, 0, 0, 1, 0, 0, 0, 1],
        [0.92667, 0.092514, -0.019184, 0.021191, 0.964503, 0.014306, 0.008437, 0.054813, 0.93675],
        [0.89572, 0.13333, -0.02905, 0.029997, 0.9454, 0.024603, 0.013027, 0.104707, 0.882266],
        [0.905871, 0.127791, -0.033662, 0.026856, 0.941251, 0.031893, 0.01341, 0.148296, 0.838294],
        [0.948035, 0.08949, -0.037526, 0.014364, 0.946792, 0.038844, 0.010853, 0.193991, 0.795156],
        [1.017277, 0.027029, -0.044306, -0.006113, 0.958479, 0.047634, 0.006379, 0.248708, 0.744913],
        [1.104996, -0.046633, -0.058363, -0.032137, 0.971635, 0.060503, 0.001336, 0.317922, 0.680742],
        [1.193214, -0.109812, -0.083402, -0.058496, 0.97941, 0.079086, -0.002346, 0.403492, 0.598854],
        [1.257728, -0.139648, -0.118081, -0.078003, 0.975409, 0.102594, -0.003316, 0.501214, 0.502102],
        [1.278864, -0.125333, -0.153531, -0.084748, 0.957674, 0.127074, -0.000989, 0.601151, 0.399838],
        [1.255528, -0.076749, -0.178779, -0.078411, 0.930809, 0.147602, 0.004733, 0.691367, 0.3039],
    ])

    private static func matrices(_ values: [[Double]]) -> [LinearRGBMatrix3x3] {
        values.map(LinearRGBMatrix3x3.init)
    }
}
