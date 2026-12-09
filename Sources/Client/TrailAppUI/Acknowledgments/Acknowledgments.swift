import Foundation
import TrailLogging

/// The third-party software Trail ships and the license texts, as `Apps/Shared/Acknowledgments.json`
/// (generated from `THIRD_PARTY_LICENSES.txt` by `scripts/generate-credits.py`). Both apps bundle the
/// JSON and show it verbatim: the data is never localized, only the screen around it is.
public struct Acknowledgments: Decodable, Sendable, Equatable {
    public struct Item: Decodable, Sendable, Equatable {
        /// Component name and version, as the notices file names it.
        public let name: String
        /// Holder, license and source, as the notices file words it. Empty when the entry is a note.
        public let detail: String
    }

    public struct Group: Decodable, Sendable, Equatable {
        public let title: String
        public let items: [Item]
        /// Paragraphs the notices file puts under the list.
        public let notes: [String]

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            title = try container.decode(String.self, forKey: .title)
            items = try container.decode([Item].self, forKey: .items)
            notes = try container.decodeIfPresent([String].self, forKey: .notes) ?? []
        }

        private enum CodingKeys: String, CodingKey { case title, items, notes }
    }

    public struct LicenseText: Decodable, Sendable, Equatable {
        public let title: String
        public let text: String
    }

    public let intro: String
    public let groups: [Group]
    public let licenseTexts: [LicenseText]

    private static let log = TrailLogger(.app, "acknowledgments")

    /// Reads `Acknowledgments.json` from the app bundle. A missing or unreadable file is logged and
    /// answers nil, so the screen can show its empty state instead of crashing.
    public static func load(from bundle: Bundle = .main) -> Acknowledgments? {
        guard let url = bundle.url(forResource: "Acknowledgments", withExtension: "json") else {
            log.error("Acknowledgments.json is missing from the app bundle")
            return nil
        }
        do {
            return try JSONDecoder().decode(Acknowledgments.self, from: Data(contentsOf: url))
        } catch {
            log.error("Could not read Acknowledgments.json: \(error: error)")
            return nil
        }
    }
}
