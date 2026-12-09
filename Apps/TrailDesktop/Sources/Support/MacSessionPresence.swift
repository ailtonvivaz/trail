import CoreGraphics
import Foundation

/// Whether a person can be at this Mac: its login session is the one on the console and the
/// screen is not locked. Trail Desktop counts as the pairing approver (so the Mac accepts nearby
/// pairing requests and announces `np=1` on the network) only while this holds: an unattended or
/// locked Mac must not collect prompts nobody can answer, nor tell the network that Trail is open.
enum MacSessionPresence {
    /// The current session, read now. `false` when the system gives no session at all.
    static func isAtTheMac() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return isAttended(session)
    }

    /// The dictionary key of `kCGSessionOnConsoleKey`. Its string is `kCGSSessionOnConsoleKey`
    /// (two S), so the symbol's name written as a literal never matches and reads as "not here".
    static let onConsoleKey = kCGSessionOnConsoleKey as String

    /// On the console (not switched out to another user) and `CGSSessionScreenIsLocked` absent or
    /// false (the key only exists while the screen is locked).
    static func isAttended(_ session: [String: Any]) -> Bool {
        let onConsole = session[onConsoleKey] as? Bool ?? false
        let locked = session["CGSSessionScreenIsLocked"] as? Bool ?? false
        return onConsole && !locked
    }
}
