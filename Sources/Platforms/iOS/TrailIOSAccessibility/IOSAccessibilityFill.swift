import Foundation
import TrailRuntime

/// The pure half of a `fill` resolved on the host's accessibility tree: where to put the caret,
/// how much to delete, and how to find the field again after its text changed.
///
/// Tapping a field's activation point
/// leaves the caret wherever UIKit puts it, which in a multi-line field is the end of the first
/// line, and the last line survives a blind burst of deletes. The caret goes to the real end by
/// tapping near the bottom-right corner inside the frame, and every pass is read back.
public enum IOSAccessibilityFill {
    /// Deletes beyond the content's length, for composed characters and a caret that is not
    /// quite at the end.
    public static let deleteMargin = 4
    /// Passes after the first when the read-back still finds text.
    public static let maximumExtraPasses = 2
    /// A secure field's content is never read, so its length is unknown. iOS clears a secure
    /// field on the first delete after it becomes first responder; the rest is margin, and
    /// deleting in an empty field does nothing.
    public static let secureDeleteCount = 64

    /// Points to try for the caret, best first: the bottom-right corner just inside the frame,
    /// then further left along the bottom edge (a clear button may sit in the corner), then the
    /// activation point. The caller hit-tests each and keeps the first that lands on the field.
    public static func caretPoints(
        for candidate: IOSAccessibilityCandidate,
        activationPoint: NormalizedPoint,
        geometry: ScreenGeometry
    ) -> [NormalizedPoint] {
        var points: [NormalizedPoint] = []
        if let frame = candidate.frameInScreenPoints, frame.width > 0, frame.height > 0 {
            let insetX = min(8, frame.width / 4)
            let insetY = min(6, frame.height / 4)
            let y = frame.y + frame.height - insetY
            for x in [frame.x + frame.width - insetX, frame.x + frame.width * 0.75, frame.x + frame.width * 0.5] {
                if let point = normalized(x: x, y: y, geometry: geometry) {
                    points.append(point)
                }
            }
        }
        points.append(activationPoint)
        return points
    }

    /// The field's text, with a showing placeholder read as empty. `nil` when it cannot be read.
    public static func content(of candidate: IOSAccessibilityCandidate) -> String? {
        guard !candidate.secure else { return nil }
        guard let value = candidate.value else { return "" }
        if let placeholder = candidate.placeholder, !placeholder.isEmpty, value == placeholder {
            return ""
        }
        return value
    }

    /// How many deletes clear what `candidate` holds; 0 when it is already empty.
    ///
    /// On the first pass a value equal to the placeholder is ambiguous: an empty field showing its
    /// placeholder and a field holding that very text read the same. Deleting an empty field is
    /// harmless, so the first pass deletes it as text (measured on a React Native
    /// field: skipping it left "Trail Sample" in place and the clear read back as empty). After
    /// that pass the real text is gone, so a later read of the placeholder means empty.
    public static func deleteCount(for candidate: IOSAccessibilityCandidate, firstPass: Bool) -> Int {
        if candidate.secure { return secureDeleteCount }
        if firstPass, let placeholder = candidate.placeholder, !placeholder.isEmpty,
           candidate.value == placeholder
        {
            return max(placeholder.count, placeholder.utf16.count) + deleteMargin
        }
        guard let content = content(of: candidate), !content.isEmpty else {
            // The caret tap on a field that already has focus opens the edit menu, and the next
            // key only dismisses it (measured: `type "ab"` wrote "b"). A few deletes on
            // the first pass absorb that key even when the field reads empty, so the first
            // character of the new text is never the one swallowed.
            return firstPass ? deleteMargin : 0
        }
        // Grapheme clusters and UTF-16 units disagree for emoji; one delete removes one cluster
        // on iOS, so the larger of the two keeps a mismatch from leaving a tail.
        return max(content.count, content.utf16.count) + deleteMargin
    }

    /// The same field after its text changed. A target that named the old text no longer
    /// matches, so the text entry element covering the old frame answers instead.
    public static func locate(
        _ target: ElementTarget,
        near frame: ScreenRect?,
        in surface: IOSAccessibilitySurface
    ) -> IOSAccessibilityCandidate? {
        let matching = surface.candidates.filter {
            IOSAccessibilityCandidateMatching.matches(target, $0) && isTextEntry($0)
        }
        if matching.count == 1 { return matching[0] }
        guard let frame else {
            guard let ordinal = target.ordinal, matching.indices.contains(ordinal) else {
                return nil
            }
            return matching[ordinal]
        }
        let pool = matching.isEmpty ? surface.candidates.filter(isTextEntry) : matching
        let best = pool
            .compactMap { candidate in
                candidate.frameInScreenPoints.map { (candidate, overlap(frame, $0)) }
            }
            .max { $0.1 < $1.1 }
        guard let best, best.1 >= 0.5 else { return nil }
        return best.0
    }

    public static func isTextEntry(_ candidate: IOSAccessibilityCandidate) -> Bool {
        guard candidate.role != nil else { return false }
        switch IOSAccessibilityRoles.canonical(role: candidate.role, subrole: candidate.subrole) {
        case .textField, .secureTextField, .textArea, .searchField: return true
        default: return candidate.secure
        }
    }

    public static func overlap(_ lhs: ScreenRect, _ rhs: ScreenRect) -> Double {
        let left = max(lhs.x, rhs.x)
        let right = min(lhs.x + lhs.width, rhs.x + rhs.width)
        let top = max(lhs.y, rhs.y)
        let bottom = min(lhs.y + lhs.height, rhs.y + rhs.height)
        guard right > left, bottom > top else { return 0 }
        let intersection = (right - left) * (bottom - top)
        let union = lhs.width * lhs.height + rhs.width * rhs.height - intersection
        return union > 0 ? intersection / union : 0
    }

    private static func normalized(x: Double, y: Double, geometry: ScreenGeometry) -> NormalizedPoint? {
        let viewport = geometry.viewportInScreenPoints
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        return try? NormalizedPoint(
            x: (x - viewport.x) / viewport.width,
            y: (y - viewport.y) / viewport.height
        )
    }
}
