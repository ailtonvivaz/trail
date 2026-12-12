import CoreGraphics
import Foundation

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Platform font measurement for single-line callout labels, avoiding hidden SwiftUI probe views.
enum PlatformTextMetrics {
    @MainActor
    static func calloutMediumWidth(_ text: String) -> CGFloat {
        #if os(macOS)
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .regular), weight: .medium)
        #else
        let font = UIFont.preferredFont(forTextStyle: .callout)
        #endif
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}
