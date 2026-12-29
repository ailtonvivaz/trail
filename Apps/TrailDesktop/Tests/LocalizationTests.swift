import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Localization")
struct LocalizationTests {
    @Test("Every visible key has English, Brazilian Portuguese and Simplified Chinese values")
    func catalogParity() throws {
        let strings = try catalogStrings()

        #expect(!strings.isEmpty)
        for (key, value) in strings {
            let entry = try #require(value as? [String: Any], "Malformed entry: \(key)")
            let localizations = try #require(entry["localizations"] as? [String: Any], "Missing localizations: \(key)")
            // "Don't Translate" leaves the key out of every non-source table, and with semantic keys
            // the app then shows the raw key (`network.requests`) in pt-BR. A technical term keeps
            // its English value by repeating it in pt-BR instead.
            #expect(
                entry["shouldTranslate"] as? Bool != false,
                "Don't Translate shows the raw key outside English; repeat the value in pt-BR: \(key)"
            )
            for locale in ["en", "pt-BR", "zh-Hans"] {
                let localization = try #require(
                    localizations[locale] as? [String: Any],
                    "Missing \(locale): \(key)"
                )
                // A plural key carries one string unit per category (`one`, `other`) instead of one.
                let units: [[String: Any]]
                if let stringUnit = localization["stringUnit"] as? [String: Any] {
                    units = [stringUnit]
                } else {
                    let plural = try #require(
                        (localization["variations"] as? [String: Any])?["plural"] as? [String: Any],
                        "Missing \(locale) string unit: \(key)"
                    )
                    #expect(plural["other"] != nil, "Missing \(locale) plural other: \(key)")
                    units = try plural.map { category, variation in
                        try #require(
                            (variation as? [String: Any])?["stringUnit"] as? [String: Any],
                            "Missing \(locale) \(category) string unit: \(key)"
                        )
                    }
                }
                for unit in units {
                    let localizedValue = try #require(
                        unit["value"] as? String,
                        "Missing \(locale) value: \(key)"
                    )
                    #expect(
                        !localizedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        "Empty \(locale) value: \(key)"
                    )
                }
            }
        }
    }

    @Test("Active Tool localization families exist in the String Catalog")
    func activeToolFamiliesExist() throws {
        let catalogKeys = Set(try catalogStrings().keys)
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        let sourceFiles = [
            "Models/DesktopApplicationContextModels.swift",
            "Models/DesktopHostCameraModels.swift",
            "Views/AccessibilityInspectorView.swift",
            "Views/ApplicationPill.swift",
            "Views/CameraInspectorView.swift",
            "Views/DeepLinksInspectorView.swift",
            "Views/PerformanceInspectorView.swift",
            "Views/PerformanceMetricsDetailView.swift",
            "Views/PushFields.swift",
            "Views/PushInspectorView.swift",
            "Views/LogsDetailView.swift",
        ]
        let keyPattern = try NSRegularExpression(
            pattern: #"\"((?:accessibility\.application|application\.context|camera\.(?:cold_boot|host_catalog)|deep_links|performance|push)\.[a-z0-9_.]+)\""#
        )
        var sourceKeys: Set<String> = []

        for relativePath in sourceFiles {
            let contents = try String(
                contentsOf: sourceRoot.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            let matches = keyPattern.matches(
                in: contents,
                range: NSRange(contents.startIndex..., in: contents)
            )
            for match in matches {
                guard let range = Range(match.range(at: 1), in: contents) else { continue }
                sourceKeys.insert(String(contents[range]))
            }
        }

        // These identifiers name UI automation targets; they are not visible copy.
        sourceKeys.subtract([
            "performance.retry",
        ])
        sourceKeys.formUnion([
            "action.delete",
            "action.edit",
            "action.save",
            "input.app_switcher",
            "input.app_switcher_help",
            "input.shake",
            "input.shake_help",
            "inspector.deep_links",
            "inspector.push",
        ])

        for key in sourceKeys.sorted() {
            #expect(catalogKeys.contains(key), "Missing String Catalog entry: \(key)")
        }
    }

    @Test("Native interpolation keys match the String Catalog")
    func nativeInterpolationKeys() {
        let attempt = 3
        let reconnecting = LocalizedStringResource("surface.mirror.attempt \(attempt)")
        #expect(reconnecting.key == "surface.mirror.attempt %lld")

        let coordinate = "12.5"
        let frame = LocalizedStringResource(
            "accessibility.element.frame_value \(coordinate) \(coordinate) \(coordinate) \(coordinate)"
        )
        #expect(frame.key == "accessibility.element.frame_value %@ %@ %@ %@")

        let activityCount = 2
        let activities = LocalizedStringResource("runtime.status.activity_count \(activityCount)")
        #expect(activities.key == "runtime.status.activity_count %lld")

        let filter = "process:Trail"
        #expect(LocalizedStringResource("logs.remove_filter \(filter)").key == "logs.remove_filter %@")

        let pendingCount = 4
        #expect(LocalizedStringResource("logs.pending \(pendingCount)").key == "logs.pending %lld")
        #expect(LocalizedStringResource("logs.dropped \(pendingCount)").key == "logs.dropped %lld")
        #expect(LocalizedStringResource("logs.status.reconnecting \(attempt)").key == "logs.status.reconnecting %lld")
        #expect(LocalizedStringResource("performance.retrying \(attempt)").key == "performance.retrying %lld")
        #expect(LocalizedStringResource("network.dropped \(pendingCount)").key == "network.dropped %lld")
        #expect(LocalizedStringResource("network.new_count \(pendingCount)").key == "network.new_count %lld")
        #expect(LocalizedStringResource("logs.new_count \(pendingCount)").key == "logs.new_count %lld")
        #expect(LocalizedStringResource("network.status.reconnecting \(attempt)").key == "network.status.reconnecting %lld")

        #expect(
            LocalizedStringResource("settings.platforms.android.frame_advisory_count \(4)").key
                == "settings.platforms.android.frame_advisory_count %lld"
        )
        #expect(
            LocalizedStringResource("settings.platforms.toolchain_title \("Xcode") \("27.0")").key
                == "settings.platforms.toolchain_title %@ %@"
        )
        #expect(
            LocalizedStringResource("settings.platforms.ios.payload_skew_detail \("26.2") \("27.0")").key
                == "settings.platforms.ios.payload_skew_detail %@ %@"
        )
        #expect(
            LocalizedStringResource("remote.disabled_clients_notice \(2)").key
                == "remote.disabled_clients_notice %lld"
        )
        #expect(
            LocalizedStringResource("remote.qr_expires \(114)").key
                == "remote.qr_expires %lld"
        )
    }

    @Test("Runtime recovery actions use localized catalog keys")
    func runtimeRecoveryActionsAreLocalized() {
        #expect(DesktopRuntimeRecoveryAction.allCases.map(\.localizedTitle.key) == [
            "runtime.action.retry_bootstrap",
            "runtime.action.reprobe",
        ])
    }

    @Test("Inspector groups expose the stable Tool tabs")
    func inspectorToolCatalog() {
        #expect(InspectorGroup.allCases.map(\.rawValue) == ["device", "inspect", "simulate", "observe"])
        #expect(InspectorGroup.allCases.map(\.localizedTitle.key) == [
            "inspector.group.device",
            "inspector.group.inspect",
            "inspector.group.simulate",
            "inspector.group.observe",
        ])
        #expect(InspectorGroup.allCases.flatMap(\.tools) == InspectorTool.allCases)
        #expect(InspectorTool.allCases.map(\.rawValue) == [
            "info",
            "applications",
            "permissions",
            "accessibilitySettings",
            "accessibilityElements",
            "screenReader",
            "appData",
            "location",
            "deepLinks",
            "push",
            "camera",
            "microphone",
            "logs",
            "crashes",
            "network",
            "performance",
        ])
        #expect(InspectorTool.allCases.map(\.localizedTitle.key) == [
            "inspector.info",
            "inspector.applications",
            "inspector.permissions",
            "inspector.accessibility_settings",
            "inspector.accessibility_elements",
            "inspector.screen_reader",
            "inspector.app_data",
            "inspector.location",
            "inspector.deep_links",
            "inspector.push",
            "inspector.camera",
            "inspector.microphone",
            "inspector.logs",
            "inspector.crashes",
            "inspector.network",
            "inspector.performance",
        ])
        for tool in InspectorTool.allCases {
            #expect(tool.group.tools.contains(tool))
        }
    }
}

extension LocalizationTests {
    @Test("Device and simulator diagnostic codes and error reasons map to catalog keys")
    func deviceCodesMapToCatalogKeys() throws {
        let catalogKeys = Set(try catalogStrings().keys)
        let performanceCodes = [
            "ios_performance_target_unresolved", "ios_performance_process_unavailable",
            "ios_performance_network_throughput_unavailable", "ios_performance_frames_unavailable",
            "ios_performance_hang_unavailable", "ios_performance_memory_footprint_unavailable",
            "ios_performance_disk_io_unavailable", "ios_performance_disk_io_rate_unavailable",
            "ios_performance_file_descriptors_unavailable", "ios_performance_threads_unavailable",
            "ios_performance_connections_unavailable", "ios_performance_process_detail_unavailable",
            "ios_device_performance_target_unresolved", "ios_device_process_metrics_unavailable",
            "ios_device_performance_cpu_unavailable", "ios_device_performance_memory_unavailable",
            "ios_device_performance_threads_unavailable", "ios_device_performance_disk_io_unavailable",
            "ios_device_graphics_unavailable", "ios_device_performance_frames_device_wide",
            "ios_device_graphics_sample", "ios_device_system_sample",
        ]
        for code in performanceCodes {
            let diagnostic = DesktopPerformanceDiagnostic(code: code, message: "daemon text")
            let key = try #require(diagnostic.localizedMessage, "No text for \(code)").key
            #expect(catalogKeys.contains(key), "Missing String Catalog entry: \(key)")
        }
        #expect(DesktopPerformanceDiagnostic(code: "something_new", message: "x").localizedMessage == nil)

        for code in ["usbmuxd_unavailable", "idevice_library_abi_mismatch", "adb_client_unresolved",
                     "adb_server_version_mismatch"] {
            let probe = DesktopHostReadinessProbe(
                adapterID: "a", platform: .iOS, status: .blocked, availableDeviceCount: 0, diagnosticCode: code
            )
            let key = try #require(probe.localizedDiagnostic, "No text for \(code)").key
            #expect(catalogKeys.contains(key), "Missing String Catalog entry: \(key)")
        }

        let reasons = [
            "media_status_unavailable", "media_stream_refused", "media_stream_open_failed", "media_stop_failed",
            "screenshot_failed", "screen_size_unavailable", "device_preparing", "session_open_failed",
            "use_stopped", "character_untypeable", "focus_not_acquired", "ui_orientation_unknown",
            "application_changes_unavailable", "requires_dev_signed_app", "ios_device_clipboard_text_promised",
            "push_requires_simulator", "notifications_not_authorized", "push_invalid_apns", "push_wrong_application",
            "push_too_large", "push_background_rejected", "push_rejected", "push_requires_debug",
            "push_requires_firebase", "push_run_as", "push_invalid_firebase", "push_firebase_limit",
        ]
        for reason in reasons {
            let error = PresentationError.map(TrailClientError(
                code: .capabilityUnavailable, message: "daemon text",
                details: [.init(key: "reason", value: reason)]
            ))
            let key = error.localizationKey.key
            #expect(key != "error.capability_unavailable", "\(reason) fell to the generic text")
            #expect(catalogKeys.contains(key), "Missing String Catalog entry: \(key)")
        }
    }
}

private func catalogStrings() throws -> [String: Any] {
    let sourceFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Resources/Localizable.xcstrings")
    let data = try Data(contentsOf: sourceFile)
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require(root["strings"] as? [String: Any])
}
