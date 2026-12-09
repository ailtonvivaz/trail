import ArgumentParser
import Foundation
import TrailClient

struct LocationCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "location",
        abstract: "Read, set, or clear a device's location; search places; manage saved places; drive a trip.",
        subcommands: [
            Get.self, Set.self, Clear.self, Search.self, Places.self, Place.self,
            Trip.self,
        ]
    )

    struct Set: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Set a latitude and longitude on one device; ends a running trip."
        )

        @Option(name: .long, help: TrailCLIHelp.device)
        var device: String?

        @Option(
            name: .long,
            parsing: .unconditional,
            help: "Latitude from -90 through 90 degrees."
        )
        var latitude: Double

        @Option(
            name: .long,
            parsing: .unconditional,
            help: "Longitude from -180 through 180 degrees."
        )
        var longitude: Double

        @Option(name: .long, help: "Name of the place, so the location is titled with it and remembered.")
        var name: String?

        @Option(name: .long, help: "Address line of the place (needs --name).")
        var detail: String?

        @Option(name: .long, help: "Map resolver ID of the place, as search prints it (needs --name).")
        var placeID: String?

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        @OptionGroup var confirmation: TrailConfirmationOptions

        mutating func run() async throws {
            let confirm = confirmation.confirm
            let name = self.name
            let detail = self.detail
            let placeID = self.placeID
            if name == nil, detail != nil || placeID != nil {
                throw ValidationError("--detail and --place-id need --name.")
            }
            try await runCommand(command: "location set", json: json) { environment, output in
                let coordinates = try LocationCoordinates(latitude: latitude, longitude: longitude)
                let place = name.map {
                    LocationPlace(name: $0, detail: detail, coordinates: coordinates, placeID: placeID)
                }
                let selected = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                )
                let result = try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                    try await environment.setLocation(
                        selected.deviceID,
                        latitude,
                        longitude,
                        place
                    )
                }
                try output.success(
                    command: "location set",
                    payload: result,
                    json: json,
                    human: "Location set to \(latitude),\(longitude) on \(selected.deviceID)."
                )
            }
        }
    }

    struct Clear: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "clear",
            abstract: "Clear the simulated location of one device."
        )

        @Option(name: .long, help: TrailCLIHelp.device)
        var device: String?

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            try await runCommand(command: "location clear", json: json) { environment, output in
                let selected = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                )
                let result = try await environment.clearLocation(selected.deviceID)
                try output.success(
                    command: "location clear",
                    payload: result,
                    json: json,
                    human: "Simulated location cleared on \(selected.deviceID)."
                )
            }
        }
    }
}

extension LocationCommand {
    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "get",
            abstract: "Read the location of one device: its own fix when it reports one, else what Trail applied."
        )

        @Option(name: .long, help: TrailCLIHelp.device)
        var device: String?

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            try await runCommand(command: "location get", json: json) { environment, output in
                let selected = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                )
                let result = try await environment.location.current(selected.deviceID)
                try output.success(
                    command: "location get",
                    payload: result,
                    json: json,
                    human: locationStateText(result)
                )
            }
        }
    }

    struct Search: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "search",
            abstract: "Find places by text, ranked near the device when one is named."
        )

        @Argument(help: "What to look for: a name or an address.")
        var query: String

        @Option(name: .long, help: "How many places to print, 1 through 10 (default 5).")
        var limit: Int?

        @Option(name: .long, help: TrailCLIHelp.device)
        var device: String?

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            let query = self.query
            let limit = self.limit
            try await runCommand(command: "location search", json: json) { environment, output in
                // The device only ranks the results: without --device, the search still runs.
                var deviceID: String?
                if let device {
                    deviceID = try await selectDevice(
                        explicitDeviceID: device,
                        environment: environment,
                        output: output
                    ).deviceID
                }
                let result = try await environment.location.search(query, deviceID, limit)
                try output.success(
                    command: "location search",
                    payload: result,
                    json: json,
                    human: locationSearchText(result)
                )
            }
        }
    }

    struct Places: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "places",
            abstract: "List the recent and pinned places."
        )

        @Flag(name: .long, help: "Emit one stable JSON result envelope.")
        var json = false

        mutating func run() async throws {
            try await runCommand(command: "location places", json: json) { environment, output in
                let library = try await environment.location.places()
                try output.success(
                    command: "location places",
                    payload: library,
                    json: json,
                    human: locationPlacesText(library)
                )
            }
        }
    }

    struct Place: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "place",
            abstract: "Save, pin, unpin, or delete a saved place.",
            subcommands: [Save.self, Pin.self, Unpin.self, Delete.self]
        )

        struct Save: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "save",
                abstract: "Save a place; with --id, update that place."
            )

            @Option(name: .long, help: "Place name.")
            var name: String

            @Option(name: .long, parsing: .unconditional, help: "Latitude from -90 through 90 degrees.")
            var latitude: Double

            @Option(name: .long, parsing: .unconditional, help: "Longitude from -180 through 180 degrees.")
            var longitude: Double

            @Option(name: .long, help: "ID of the place to update. Omit to add a new place.")
            var id: String?

            @Option(name: .long, help: "Address line of the place.")
            var detail: String?

            @Option(name: .long, help: "Map resolver ID of the place, as search prints it.")
            var placeID: String?

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                let name = self.name
                let detail = self.detail
                let placeID = self.placeID
                let coordinates = try LocationCoordinates(latitude: latitude, longitude: longitude)
                let id = try id.map { try locationIdentifier($0) }
                try await runCommand(command: "location place save", json: json) { environment, output in
                    let library = try await environment.location.savePlace(
                        id, name, detail, coordinates, placeID, nil
                    )
                    try output.success(
                        command: "location place save",
                        payload: library,
                        json: json,
                        human: "Place \(name) saved.\n" + locationPlacesText(library)
                    )
                }
            }
        }

        struct Pin: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "pin",
                abstract: "Pin a place: it stays at the top and is never pruned from the recents."
            )

            @Argument(help: "Place ID.")
            var id: String

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                let id = try locationIdentifier(self.id)
                try await runCommand(command: "location place pin", json: json) { environment, output in
                    let library = try await environment.location.setPlacePinned(id, true)
                    try output.success(
                        command: "location place pin",
                        payload: library,
                        json: json,
                        human: "Place pinned.\n" + locationPlacesText(library)
                    )
                }
            }
        }

        struct Unpin: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "unpin",
                abstract: "Unpin a place: it goes back to the recents and can be pruned."
            )

            @Argument(help: "Place ID.")
            var id: String

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                let id = try locationIdentifier(self.id)
                try await runCommand(command: "location place unpin", json: json) { environment, output in
                    let library = try await environment.location.setPlacePinned(id, false)
                    try output.success(
                        command: "location place unpin",
                        payload: library,
                        json: json,
                        human: "Place unpinned.\n" + locationPlacesText(library)
                    )
                }
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "delete",
                abstract: "Delete a saved place."
            )

            @Argument(help: "Place ID.")
            var id: String

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                let id = try locationIdentifier(self.id)
                try await runCommand(command: "location place delete", json: json) { environment, output in
                    let library = try await environment.location.deletePlace(id)
                    try output.success(
                        command: "location place delete",
                        payload: library,
                        json: json,
                        human: "Place deleted.\n" + locationPlacesText(library)
                    )
                }
            }
        }
    }

    struct Trip: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "trip",
            abstract: "Drive one device to a place and control the trip; any client may control it.",
            subcommands: [
                Start.self, Pause.self, Resume.self, Stop.self, Status.self, Configure.self,
            ]
        )

        struct Start: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "start",
                abstract: "Start a trip to a place; it replaces the device's running trip.",
                discussion: """
                    The destination is latitude,longitude or free text (the first hit near the \
                    device wins; the output says which place was chosen). To choose first, run \
                    trail location search and pass the ID it prints with --place-id.
                    """
            )

            // `allUnrecognized` lets a negative coordinate (`-23.55,-46.63`) through as the
            // destination instead of being read as an unknown option; the words are rejoined.
            @Argument(
                parsing: .allUnrecognized,
                help: "Destination: latitude,longitude or text."
            )
            var destinationWords: [String] = []

            @Option(name: .long, help: "Map resolver ID of the destination, as search prints it.")
            var placeID: String?

            @Option(name: .long, help: "How the device travels: car, walk, run, or bike.")
            var mode: String

            @Option(name: .long, help: TrailCLIHelp.device)
            var device: String?

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            @OptionGroup var confirmation: TrailConfirmationOptions

            mutating func run() async throws {
                guard let mode = LocationTravelMode(rawValue: self.mode) else {
                    throw ValidationError("--mode must be car, walk, run, or bike.")
                }
                let destination: String? = destinationWords.isEmpty ? nil : destinationWords.joined(separator: " ")
                guard (destination == nil) != (placeID == nil) else {
                    throw ValidationError("Give exactly one destination: the argument or --place-id.")
                }
                let placeID = self.placeID
                let confirm = confirmation.confirm
                try await runCommand(command: "location trip start", json: json) { environment, output in
                    let selected = try await selectDevice(
                        explicitDeviceID: device,
                        environment: environment,
                        output: output
                    )
                    let target: LocationTripDestination
                    if let placeID {
                        target = .placeID(placeID)
                    } else if let destination {
                        target = try locationTripDestination(destination)
                    } else {
                        throw ValidationError("Give exactly one destination: the argument or --place-id.")
                    }
                    let status = try await TrailCallConfirmation.$isConfirmed.withValue(confirm) {
                        try await environment.location.startTrip(selected.deviceID, target, mode)
                    }
                    try output.success(
                        command: "location trip start",
                        payload: status,
                        json: json,
                        human: locationTripText(status)
                    )
                }
            }
        }

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "status",
                abstract: "Read the trip of one device."
            )

            @Option(name: .long, help: TrailCLIHelp.device)
            var device: String?

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                try await runCommand(command: "location trip status", json: json) { environment, output in
                    let selected = try await selectDevice(
                        explicitDeviceID: device,
                        environment: environment,
                        output: output
                    )
                    let status = try await environment.location.trip(selected.deviceID)
                    try output.success(
                        command: "location trip status",
                        payload: status,
                        json: json,
                        human: locationTripText(status)
                    )
                }
            }
        }

        struct Configure: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "configure",
                abstract: "Change how the trip travels (car, walk, run, or bike); only the speed changes."
            )

            @Option(name: .long, help: "car, walk, run, or bike.")
            var mode: String

            @Option(name: .long, help: TrailCLIHelp.device)
            var device: String?

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                guard let mode = LocationTravelMode(rawValue: self.mode) else {
                    throw ValidationError("--mode must be car, walk, run, or bike.")
                }
                try await runTripControl(
                    command: "location trip configure",
                    action: .configure,
                    mode: mode,
                    device: device,
                    json: json
                )
            }
        }

        struct Pause: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "pause",
                abstract: "Pause the trip of one device."
            )

            @Option(name: .long, help: TrailCLIHelp.device)
            var device: String?

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                try await runTripControl(
                    command: "location trip pause", action: .pause, mode: nil, device: device, json: json
                )
            }
        }

        struct Resume: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "resume",
                abstract: "Resume the paused trip of one device."
            )

            @Option(name: .long, help: TrailCLIHelp.device)
            var device: String?

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                try await runTripControl(
                    command: "location trip resume", action: .resume, mode: nil, device: device, json: json
                )
            }
        }

        struct Stop: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "stop",
                abstract: "Stop the trip of one device."
            )

            @Option(name: .long, help: TrailCLIHelp.device)
            var device: String?

            @Flag(name: .long, help: "Emit one stable JSON result envelope.")
            var json = false

            mutating func run() async throws {
                try await runTripControl(
                    command: "location trip stop", action: .stop, mode: nil, device: device, json: json
                )
            }
        }
    }
}

/// Pause, resume, stop and configure share one path: select the device, control, print the trip.
private func runTripControl(
    command: String,
    action: LocationTripControlAction,
    mode: LocationTravelMode?,
    device: String?,
    json: Bool
) async throws {
    try await runCommand(command: command, json: json) { environment, output in
        let selected = try await selectDevice(
            explicitDeviceID: device,
            environment: environment,
            output: output
        )
        let status = try await environment.location.controlTrip(selected.deviceID, action, mode)
        try output.success(
            command: command,
            payload: status,
            json: json,
            human: locationTripText(status)
        )
    }
}

/// `latitude,longitude`, or free text.
private func locationTripDestination(_ value: String) throws -> LocationTripDestination {
    let parts = value.split(separator: ",", omittingEmptySubsequences: false)
    if parts.count == 2,
        let latitude = Double(parts[0].trimmingCharacters(in: .whitespaces)),
        let longitude = Double(parts[1].trimmingCharacters(in: .whitespaces))
    {
        return .coordinates(try LocationCoordinates(latitude: latitude, longitude: longitude))
    }
    // An unrecognized `-option` swallowed by the destination is a typo, not a place.
    if value.hasPrefix("-") {
        throw ValidationError("Unknown option \(value.split(separator: " ")[0]).")
    }
    return .query(value)
}

private func locationIdentifier(_ value: String) throws -> UUID {
    guard let id = UUID(uuidString: value) else {
        throw ValidationError("\(value) is not a place ID.")
    }
    return id
}

/// Place names and addresses come from Apple Maps or another client: printed terminal-safe, like the logs.
private func placeText(_ place: LocationPlace) -> String {
    terminalSafeLogText(place.detail.map { "\(place.name), \($0)" } ?? place.name)
}

private func locationStateText(_ result: LocationReadbackResult) -> String {
    switch result.state {
    case let .set(coordinates, provenance, _):
        let source = provenance == .trip ? " (trip)" : ""
        let title = result.place.map { "\(placeText($0)) " } ?? ""
        return "Location: \(title)\(coordinates.latitude),\(coordinates.longitude)\(source)"
    case .cleared:
        return "Location: not set"
    }
}

private func locationSearchText(_ result: LocationSearchResult) -> String {
    let lines = result.places.map {
        "\($0.coordinates.latitude),\($0.coordinates.longitude)\t\(placeText($0))"
            + ($0.placeID.map { "\t\(terminalSafeLogText($0))" } ?? "")
    }
    return lines.isEmpty ? "No places found." : lines.joined(separator: "\n")
}

private func locationPlacesText(_ library: LocationPlacesSnapshot) -> String {
    let places = library.places.map {
        "place\t\($0.id.uuidString)\t\($0.pinned ? "pinned" : "recent")\t"
            + "\($0.coordinates.latitude),\($0.coordinates.longitude)\t\(placeText($0.place))"
    }
    return places.isEmpty ? "No saved places." : places.joined(separator: "\n")
}

private func locationTripText(_ status: LocationTripStatus) -> String {
    var line = "Trip: \(status.phase.rawValue)"
    if let destination = status.destination {
        line += " to \(placeText(destination))"
    }
    if let mode = status.mode {
        line += " by \(mode.rawValue)"
    }
    if status.phase == .playing || status.phase == .paused {
        let percent = Int((status.fractionCompleted * 100).rounded())
        line += ", \(percent)%, \(Int(status.remainingMeters.rounded())) m left"
        if let seconds = status.remainingSeconds {
            line += ", ETA \(Int((seconds / 60).rounded(.up))) min"
        }
    }
    if let failure = status.failureDescription {
        line += " (\(terminalSafeLogText(failure)))"
    }
    return line
}
