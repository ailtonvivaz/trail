import AppKit
import CoreLocation
import MapKit
import SwiftUI
import TrailClient
import TrailLogging

/// `NSSearchField` with the macOS suggestion list (`NSTextSuggestionsDelegate`): MapKit autocomplete as you type
/// (UI only: the daemon is not asked), "lat, long" as a single item. A picked completion is resolved by
/// `MKLocalSearch` into a `LocationPlace` that carries the map item's identifier as `placeID`.
struct LocationSearchField: NSViewRepresentable {
    let prompt: LocalizedStringResource
    /// Biases the suggestions to where the device is; nil = no bias.
    let near: CLLocationCoordinate2D?
    let onPick: (LocationPlace) -> Void
    /// The text of a "lat, long" pair the person typed and picked.
    let onCoordinates: (String) -> Void

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = String(localized: prompt)
        field.suggestionsDelegate = context.coordinator
        // Return with nothing highlighted picks the first suggestion.
        field.sendsWholeSearchString = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit(_:))
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    enum Suggestion: Hashable {
        case coordinates(String)
        case completion(MKLocalSearchCompletion)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextSuggestionsDelegate, @MainActor MKLocalSearchCompleterDelegate {
        typealias SuggestionItemType = Suggestion
        var parent: LocationSearchField
        private let completer = MKLocalSearchCompleter()
        private var pending: ((ItemResponse) -> Void)?

        init(parent: LocationSearchField) {
            self.parent = parent
            super.init()
            completer.delegate = self
            completer.resultTypes = [.address, .pointOfInterest]
        }

        func textField(_ textField: NSTextField, provideUpdatedSuggestions responseHandler: @escaping (ItemResponse) -> Void) {
            let text = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if case let .success(pair) = DesktopLocationCoordinate.parsePair(text) {
                var item = Item(
                    representedValue: .coordinates(text),
                    title: String(localized: "location.search.use_coordinate")
                )
                item.secondaryTitle = "\(pair.latitudeText), \(pair.longitudeText)"
                responseHandler(.init(items: [item]))
                return
            }
            guard text.count >= 2 else {
                responseHandler(.init())
                return
            }
            pending = responseHandler
            if let near = parent.near {
                completer.region = .init(center: near, span: .init(latitudeDelta: 0.5, longitudeDelta: 0.5))
            }
            completer.queryFragment = text
        }

        func textField(_ textField: NSTextField, textCompletionFor item: Item) -> String? { nil }

        @objc func submit(_ field: NSSearchField) {
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            if case .success = DesktopLocationCoordinate.parsePair(text) {
                field.stringValue = ""
                resolve(.coordinates(text))
            } else if let first = completer.results.first {
                field.stringValue = ""
                resolve(.completion(first))
            }
        }

        func textField(_ textField: NSTextField, didSelect item: Item) {
            textField.stringValue = ""
            resolve(item.representedValue)
        }

        private func resolve(_ suggestion: Suggestion) {
            switch suggestion {
            case let .coordinates(text):
                parent.onCoordinates(text)
            case let .completion(completion):
                Task {
                    do {
                        guard let item = try await MKLocalSearch(request: .init(completion: completion)).start()
                            .mapItems.first else {
                            DesktopLog.application.debug("Location completion resolved to no item")
                            return
                        }
                        let coordinate = item.placemark.coordinate
                        let place = try LocationPlace(
                            name: item.name ?? completion.title,
                            detail: completion.subtitle.isEmpty ? nil : completion.subtitle,
                            coordinates: LocationCoordinates(
                                latitude: coordinate.latitude,
                                longitude: coordinate.longitude
                            ),
                            placeID: item.identifier?.rawValue
                        )
                        parent.onPick(place)
                    } catch {
                        DesktopLog.application.error("Location completion could not be resolved code=\(error: error)")
                    }
                }
            }
        }

        func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
            let items = completer.results.prefix(6).map { completion in
                var item = Item(representedValue: Suggestion.completion(completion), title: completion.title)
                item.secondaryTitle = completion.subtitle.isEmpty ? nil : completion.subtitle
                return item
            }
            pending?(.init(items: Array(items)))
        }

        func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: any Error) {
            DesktopLog.application.debug("Location autocomplete failed code=\(error: error)")
            pending?(.init())
        }
    }
}
