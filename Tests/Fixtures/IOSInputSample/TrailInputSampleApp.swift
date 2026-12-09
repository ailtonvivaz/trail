import Foundation
import SQLite3
import SwiftUI

@main
struct TrailInputSampleApp: App {
    private let appDataFixture = AppDataFixtureStore()

    var body: some Scene {
        WindowGroup {
            InputSampleView(appDataStatus: appDataFixture.status)
        }
    }
}

private struct InputSampleView: View {
    let appDataStatus: String

    @State private var text = ""
    @State private var count = 0
    @State private var showsDetail = false
    @State private var targetAtBottom = false
    @State private var movableCount = 0
    @State private var transitionState = "Idle"
    @State private var automaticState = "Idle"

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text("Trail Input Sample")
                    .font(.title2.bold())
                    .accessibilityIdentifier("sample-title")

                Text("App Data: \(appDataStatus)")
                    .font(.caption)
                    .accessibilityIdentifier("app-data-status")

                TextField("Type here", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("input-field")

                Text(text.isEmpty ? "No input" : text)
                    .accessibilityIdentifier("input-value")

                Button("Increment") {
                    count += 1
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("increment-button")

                Text("Count \(count)")
                    .accessibilityIdentifier("count-value")

                if !targetAtBottom {
                    movableButton
                }

                HStack {
                    Button("Move target") {
                        targetAtBottom.toggle()
                    }
                    .accessibilityIdentifier("move-target-button")

                    Button("No change") {}
                        .accessibilityIdentifier("no-change-button")
                }

                if targetAtBottom {
                    movableButton
                }

                Text("Movable count \(movableCount)")
                    .accessibilityIdentifier("movable-count-value")

                HStack {
                    Button("Run transition") {
                        transitionState = "Loading"
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            transitionState = "Settled"
                        }
                    }
                    .accessibilityIdentifier("transition-button")

                    Text(transitionState)
                        .accessibilityIdentifier("transition-state")
                }

                HStack {
                    Button("Arm automatic change") {
                        Task { @MainActor in
                            // Leave enough time for a separate CLI process to acquire the warm
                            // Session and capture the explicit wait baseline before this change.
                            try? await Task.sleep(for: .milliseconds(4_000))
                            automaticState = "Changing"
                            try? await Task.sleep(for: .milliseconds(200))
                            automaticState = "Settled"
                        }
                    }
                    .accessibilityIdentifier("arm-change-button")

                    Text(automaticState)
                        .accessibilityIdentifier("automatic-state")
                }

                HStack {
                    Button("Ambiguous") {}
                    Button("Ambiguous") {}
                }

                Button("Open detail") {
                    showsDetail = true
                }
                .accessibilityIdentifier("open-detail-button")

                Spacer()

                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(0 ..< 8) { index in
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color(hue: Double(index) / 8, saturation: 0.7, brightness: 0.9))
                                .frame(width: 96, height: 72)
                                .accessibilityLabel("Card \(index)")
                        }
                    }
                    .padding(.horizontal)
                }
                .accessibilityIdentifier("horizontal-cards")
            }
            .padding(24)
            .navigationDestination(isPresented: $showsDetail) {
                VStack(spacing: 16) {
                    Text("Detail screen")
                        .font(.title)
                        .accessibilityIdentifier("detail-title")
                    Text("Use Trail Back to return.")
                }
            }
        }
    }

    private var movableButton: some View {
        Button("Movable target") {
            movableCount += 1
        }
        .accessibilityIdentifier("movable-button")
    }
}

private final class AppDataFixtureStore {
    private var database: OpaquePointer?
    let status: String

    init() {
        UserDefaults.standard.set("app-data-live", forKey: "trail.fixture.message")
        UserDefaults.standard.set(3, forKey: "trail.fixture.count")
        UserDefaults.standard.set(
            ["name": "Trail", "mode": "simulator"],
            forKey: "trail.fixture.profile"
        )
        UserDefaults.standard.set(Date(timeIntervalSince1970: 1_700_000_000), forKey: "trail.fixture.date")
        UserDefaults.standard.set(Data([0x54, 0x52, 0x41, 0x49, 0x4c]), forKey: "trail.fixture.data")
        UserDefaults.standard.synchronize()

        let prepared = Self.prepareDatabase()
        database = prepared.database
        status = prepared.status
    }

    deinit {
        if let database {
            sqlite3_close(database)
        }
    }

    private static func prepareDatabase() -> (database: OpaquePointer?, status: String) {
        do {
            let documents = try FileManager.default.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let path = documents.appendingPathComponent("trail-app-data.sqlite").path
            var database: OpaquePointer?
            guard sqlite3_open(path, &database) == SQLITE_OK, let database else {
                return (nil, "SQLite open failed")
            }
            let statements = """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE IF NOT EXISTS trail_items(
                id INTEGER PRIMARY KEY,
                name TEXT NOT NULL,
                payload BLOB
            );
            DELETE FROM trail_items;
            INSERT INTO trail_items(id, name, payload) VALUES
                (1, 'one', X'0102'),
                (2, 'two', NULL),
                (3, 'three', X'545241494C');
            """
            var errorMessage: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(database, statements, nil, nil, &errorMessage) == SQLITE_OK else {
                let reason = errorMessage.map { String(cString: $0) } ?? "unknown"
                sqlite3_free(errorMessage)
                sqlite3_close(database)
                return (nil, "SQLite seed failed: \(reason)")
            }
            return (database, "Ready")
        } catch {
            return (nil, "Fixture failed: \(error)")
        }
    }
}
