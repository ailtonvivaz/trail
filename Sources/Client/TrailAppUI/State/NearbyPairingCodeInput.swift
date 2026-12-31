import Foundation

/// A valid edit of the pairing field. Offsets count ASCII digits after normalization.
/// A rejected edit leaves both the field and its selection alone.
public struct NearbyPairingCodeInput: Equatable, Sendable {
    public static let length = 6

    public let text: String
    public let cursor: Int

    /// A keystroke or deletion, including a replacement of the selected range.
    public static func edit(_ text: String, range: NSRange, replacement: String) -> Self? {
        guard text.utf8.count <= length, text.allSatisfy({ $0.isASCII && $0.isNumber }),
              range.location >= 0, range.location <= text.utf8.count,
              range.length >= 0, range.length <= text.utf8.count - range.location,
              let selection = Range(range, in: text),
              let digits = normalized(replacement), digits.count <= 1
        else { return nil }
        let edited = text.replacingCharacters(in: selection, with: digits)
        guard edited.count <= length else { return nil }
        return Self(text: edited, cursor: range.location + digits.count)
    }

    /// Pasting always replaces the whole field, even when only part of it was selected.
    public static func paste(_ source: String) -> Self? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.unicodeScalars.count <= length + 1 else { return nil }
        let groups = trimmed.split(separator: " ", omittingEmptySubsequences: false)
        guard groups.count == 1 || (groups.count == 2 && groups.allSatisfy({ $0.count == length / 2 })),
              let digits = normalized(groups.joined()), digits.count == length
        else { return nil }
        return Self(text: digits, cursor: length)
    }

    private static func normalized(_ input: String) -> String? {
        var result = ""
        for scalar in input.unicodeScalars {
            guard result.count < length, scalar.properties.generalCategory == .decimalNumber,
                  let digit = Character(scalar).wholeNumberValue else { return nil }
            result += String(digit)
        }
        return result
    }
}
