import Foundation
import Testing
import TrailClient
@testable import TrailAppUI

@Suite("Push inspector")
struct PushPayloadTests {
    @Test("The selected platform determines the native envelope, not the editor")
    func examples() throws {
        for android in [true, false] {
            let draft = PushDraft(.example(android: android, title: "Order ready", body: "Collect it"))
            #expect(draft.problem == nil)
            let fields = try PushField.read(draft.source)
            let alert = try #require(fields.alert(android: android))
            #expect(alert["title"]?.text?.isEmpty == false)
            #expect(alert["body"]?.text?.isEmpty == false)
            #expect(fields[android ? "aps" : "notification"] == nil)
            let order = android ? fields["data"]?["order"] : fields["order"]
            #expect(order?.text == "42")
            let background = PushField.example(android: android, title: "", body: "", dataOnly: true)
            #expect(background.alert(android: android) == nil)
            if android {
                #expect(background["data"]?["order"]?.text == "42")
            } else {
                #expect(background["aps"]?["content-available"]?.kind == .number)
                #expect(background["aps"]?["content-available"]?.value == "1")
            }
        }
    }

    @Test("Tree edits preserve order, escapes, exact number spelling and JSON types")
    func roundTrip() throws {
        let source = #"{"aps":{"alert":"Hello\n\"Ada\" ☕"},"order":[null,-1.20e+3,true,"42",{"a/b":"\u0041"}],"empty":{}}"#
        let fields = try PushField.read(source)
        #expect(fields.children.map(\.key) == ["aps", "order", "empty"])
        #expect(fields.alert(android: false)?["body"]?.text == "Hello\n\"Ada\" ☕")
        let values = try #require(fields["order"]?.children)
        #expect(values.map(\.kind) == [.null, .number, .boolean, .text, .object])
        #expect(values[1].value == "-1.20e+3")
        #expect(values[4]["a/b"]?.text == "A")
        let encoded = try fields.json()
        for separator in ["\n", "\r\n", "\r"] {
            let formatted = encoded.replacingOccurrences(of: "\n", with: separator)
            let roundTrip = try PushField.read(formatted)
            #expect(roundTrip.children.map(\.key) == ["aps", "order", "empty"])
            #expect(roundTrip["order"]?.children[1].value == "-1.20e+3")
        }
        #expect(encoded.contains("-1.20e+3"))
        let before = try #require(JSONSerialization.jsonObject(with: Data(source.utf8)) as? NSDictionary)
        let after = try #require(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? NSDictionary)
        #expect(before == after)
    }

    @Test("A combining mark beside a JSON delimiter stays part of the key or value")
    func combiningMark() throws {
        let mark = "\u{301}"
        let literal = "{\"\(mark)key\":\"\(mark)text\"}"
        for source in [literal, #"{"\u0301key":"\u0301text"}"#] {
            let fields = try PushField.read(source)
            #expect(fields[mark + "key"]?.text == mark + "text")
            let roundTrip = try PushField.read(fields.json())
            #expect(roundTrip[mark + "key"]?.text == mark + "text")
        }
    }

    @Test("Invalid JSON never replaces the last complete preview or becomes sendable")
    func incompleteJSON() {
        var draft = PushDraft(.example(android: false, title: "Order ready", body: "Collect it"))
        let previous = draft.fields
        for source in ["[]", "null", "{", #"{"a":1,}"#, #"{"a":1,"a":2}"#, #"{"a":01}"#, #"{"a":true}{}"#] {
            draft.type(source)
            #expect(draft.problem != nil)
            #expect(draft.incompleteJSON)
            #expect(draft.fields == previous)
            #expect(draft.source == source)
        }
        draft.edit(previous)
        #expect(!draft.incompleteJSON)
        #expect(draft.problem == nil)
        draft.type(#"{"aps":{"alert":{"title":"Edited","subtitle":"Today"}}}"#)
        #expect(draft.fields.alert(android: false)?["subtitle"]?.text == "Today")
        #expect(draft.problem == nil)
    }

    @Test("Renaming another object keeps the original APNs envelope protected in either order")
    func protectedEnvelope() throws {
        var draft = PushDraft(.example(android: false, title: "Example", body: "Body"))
        for source in [
            #"{"order":{},"aps":{"alert":"Ready"}}"#,
            #"{"aps":{"alert":"Ready"},"order":{}}"#,
        ] {
            draft.type(source)
            let original = try #require(draft.fields["aps"]?.id)
            #expect(draft.protectedAPSID == original)
            var edited = draft.fields
            let custom = try #require(edited.children.firstIndex { $0.key == "order" })
            edited.children[custom].key = "aps"
            draft.edit(edited)
            #expect(draft.problem == .duplicate("aps"))
            #expect(draft.protectedAPSID == original)
            #expect(draft.protectedAPSID != edited.children[custom].id)
            edited.children.remove(at: custom)
            draft.edit(edited)
            #expect(draft.problem == nil)
            #expect(draft.fields["aps"]?["alert"]?.text == "Ready")
        }
    }

    @Test("The tree flags incomplete keys, repeated keys and invalid numbers")
    func invalidTree() throws {
        var draft = PushDraft(.example(android: false, title: "Order ready", body: "Collect it"))
        let prior = draft.source
        var next = draft.fields
        next.children.append(PushField(key: ""))
        draft.edit(next)
        #expect(draft.problem == .missingKey)
        next.children[2] = PushField(key: "aps")
        draft.edit(next)
        #expect(draft.problem == .duplicate("aps"))
        next.children[2] = PushField(key: "amount", kind: .number, value: "1e")
        draft.edit(next)
        #expect(draft.problem == .invalidNumber)
        #expect(draft.source == prior)
        next.children[2].value = "1.2"
        draft.edit(next)
        #expect(draft.problem == nil)
        let saved = try PushField.read(draft.source)
        #expect(saved["amount"]?.value == "1.2")
    }

    @Test("Saved files belong to one app and platform and reload the current file")
    func savedPayload() throws {
        let app = "com.example.app"
        let key = PushFiles.savedKey(applicationID: app, android: false)
        #expect(key != PushFiles.savedKey(applicationID: app, android: true))
        #expect(key != PushFiles.savedKey(applicationID: "com.example.other", android: false))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).apns")
        try Data(#"{"aps":{"alert":"First"}}"#.utf8).write(to: url)
        defer {
            do { try FileManager.default.removeItem(at: url) } catch { Issue.record("Could not remove the test file") }
        }
        let data = try PushFiles.remember(url, in: [url])
        let saved = try PushFiles.savedURLs(from: data)
        #expect(saved == [url])
        #expect(try PushFiles.read(url).alert(android: false)?["body"]?.text == "First")
        try Data(#"{"aps":{"alert":"Edited"}}"#.utf8).write(to: url)
        #expect(try PushFiles.read(url).alert(android: false)?["body"]?.text == "Edited")
        try Data(repeating: 32, count: PushDraft.inputLimit + 1).write(to: url)
        #expect(throws: PushPayloadError.self) { try PushFiles.read(url) }
    }

    @Test("Push errors use localized recovery steps instead of raw platform output")
    func presentation() {
        for (reason, key) in [
            ("push_requires_simulator", "error.push.simulator"),
            ("notifications_not_authorized", "error.push.permission"),
            ("push_background_rejected", "error.push.background"),
            ("push_wrong_application", "error.push.target"),
            ("push_requires_debug", "error.push.debug"),
            ("push_requires_firebase", "error.push.firebase"),
            ("push_firebase_limit", "error.push.android_limit"),
        ] {
            let error = TrailClientError(
                code: .capabilityUnavailable, message: "Diagnostic",
                details: [.init(key: "reason", value: reason)]
            )
            #expect(TrailErrorWording.message(for: error).key == key)
        }
    }
}
