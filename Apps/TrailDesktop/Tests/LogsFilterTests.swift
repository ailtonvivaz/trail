import Foundation
import Testing
@testable import TrailDesktop

@Suite("Desktop log filters")
struct LogsFilterTests {
    @Test("Fields combine with AND while values in one field combine with OR")
    func structuredBooleanSemantics() throws {
        let filter = DesktopLogFilter(tokens: try tokens(
            "level:error",
            "level:warning",
            "category:network",
            "checkout"
        ))

        #expect(filter.matches(entry(
            severity: .error,
            message: "Checkout failed",
            category: "Network client"
        )))
        #expect(filter.matches(entry(
            severity: .warning,
            message: "Checkout is slow",
            category: "NETWORK monitor"
        )))
        #expect(!filter.matches(entry(
            severity: .info,
            message: "Checkout completed",
            category: "Network client"
        )))
        #expect(!filter.matches(entry(
            severity: .error,
            message: "Checkout failed",
            category: "Database"
        )))
        #expect(!filter.matches(entry(
            severity: .error,
            message: "Login failed",
            category: "Network client"
        )))
    }

    @Test("Free-text terms are ANDed and unknown fields remain free text")
    func freeTextAndUnknownFields() throws {
        let filter = DesktopLogFilter(tokens: try tokens("request failed", "custom:value"))

        #expect(filter.matches(entry(
            raw: "custom:value request failed with status 500",
            severity: .error,
            message: "Request failed"
        )))
        #expect(!filter.matches(entry(
            raw: "request failed with status 500",
            severity: .error,
            message: "Request failed"
        )))
    }

    @Test("Every native severity is available and level matching remains exact")
    func severitySuggestionsAndMatching() throws {
        let suggestions = DesktopLogFilterSuggestion.suggestions(
            for: "level:",
            fieldValues: DesktopLogFieldValues(),
            limit: 32
        )
        #expect(Set(suggestions.map(\.label)) == Set(
            DesktopLogSeverity.allCases.map { "level:\($0.rawValue)" }
        ))

        let errorFilter = DesktopLogFilter(tokens: try tokens("level:error"))
        #expect(errorFilter.matches(entry(severity: .error, message: "failed")))
        #expect(!errorFilter.matches(entry(severity: .critical, message: "failed")))
    }

    @Test("Autocomplete offers fields and observed structured values")
    func autocompleteUsesObservedValues() {
        var values = DesktopLogFieldValues()
        values.observe(entry(
            severity: .info,
            message: "one",
            category: "Navigation",
            subsystem: "com.trail.app",
            tag: "Lifecycle"
        ))
        values.observe(entry(
            severity: .info,
            message: "two",
            category: "Networking"
        ))

        #expect(DesktopLogFilterSuggestion.suggestions(
            for: "sub",
            fieldValues: values,
            limit: 32
        ).map(\.label) == ["subsystem:"])
        #expect(DesktopLogFilterSuggestion.suggestions(
            for: "category:net",
            fieldValues: values,
            limit: 32
        ).map(\.label) == ["category:Networking"])
        #expect(DesktopLogFilterSuggestion.suggestions(
            for: "message:",
            fieldValues: values,
            limit: 32
        ).isEmpty)
    }

    @Test("Incomplete structured drafts do not become active tokens")
    func committableDrafts() {
        #expect(!DesktopLogFilter.isCommittable(""))
        #expect(!DesktopLogFilter.isCommittable("category:"))
        #expect(DesktopLogFilter.isCommittable("plain text"))
        #expect(DesktopLogFilter.isCommittable("category:network"))
        #expect(DesktopLogFilter.isCommittable("custom:value"))
    }

    @Test("source: keeps one source; JavaScript entries carry their stack's first app frame")
    func sourceFilter() throws {
        var javascript = entry(severity: .warning, message: "[TrailSample] request failed")
        javascript.source = .javascript
        javascript.javascript = DesktopJavaScriptDetail(
            consoleType: "warn",
            isException: false,
            stack: [
                DesktopJavaScriptFrame(functionName: "log", path: "/repo/node_modules/console.js", line: 667, column: 38, isInternal: true),
                DesktopJavaScriptFrame(functionName: "fire", path: "/repo/src/Network.tsx", line: 72, column: 19, isInternal: false),
            ]
        )
        let system = entry(severity: .warning, message: "request failed")

        let onlyJavaScript = DesktopLogFilter(tokens: try tokens("source:javascript"))
        #expect(onlyJavaScript.matches(javascript))
        #expect(!onlyJavaScript.matches(system))
        #expect(DesktopLogFilter(tokens: try tokens("source:system")).matches(system))
        #expect(javascript.javascript?.origin?.shortLocation == "Network.tsx:72")
        #expect(javascript.javascript?.origin?.fullLocation == "/repo/src/Network.tsx:72:19")

        var values = DesktopLogFieldValues()
        values.observe(system)
        #expect(values.values(for: .source) == ["system"])
        values.observe(javascript)
        #expect(values.values(for: .source) == ["system", "javascript"])
    }

    @Test("Only a plain source file from a stack frame can be opened")
    func sourceFileGuard() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Network.tsx")
        try Data("export {}".utf8).write(to: source)
        let script = directory.appendingPathComponent("run.sh")
        try Data("#!/bin/sh".utf8).write(to: script)
        let executableSource = directory.appendingPathComponent("tool.js")
        try Data("x".utf8).write(to: executableSource)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableSource.path)
        let bundle = directory.appendingPathComponent("Fake.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)

        #expect(LogsSourceFile(source.path) != nil)
        #expect(LogsSourceFile(script.path) == nil)
        #expect(LogsSourceFile(executableSource.path) == nil)
        #expect(LogsSourceFile(bundle.path) == nil)
        #expect(LogsSourceFile("relative/Network.tsx") == nil)
        #expect(LogsSourceFile(directory.appendingPathComponent("missing.ts").path) == nil)
    }

    private func tokens(_ values: String...) throws -> [DesktopLogFilterToken] {
        try values.map { value in
            try #require(DesktopLogFilterToken(value))
        }
    }

    private func entry(
        raw: String? = nil,
        severity: DesktopLogSeverity,
        message: String,
        category: String? = nil,
        subsystem: String? = nil,
        tag: String? = nil
    ) -> DesktopLogEntry {
        DesktopLogEntry(
            raw: raw ?? message,
            severity: severity,
            message: message,
            tag: tag,
            subsystem: subsystem,
            category: category
        )
    }
}
