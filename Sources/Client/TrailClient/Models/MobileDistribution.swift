import Foundation

/// The download page Trail Mobile shares when no computer is paired. The page selects the
/// appropriate download for the computer.
///
/// Trail for iPhone and iPad has no install link here: the pairing link (`gettrail.dev/pair`)
/// opens the app when it is installed and sends to the install page when it is not.
public enum TrailMobileDistribution {
    public static let macDownloadURL = URL(string: "https://gettrail.dev")!
}
