import MCP
import Testing
import TrailClient
@testable import TrailMCP

@Suite("TrailMCP microphone")
struct TrailMCPMicrophoneToolTests {
    @Test("microphone controls and saved inputs are discoverable alongside the camera")
    func toolset() {
        let client = FakeTrailMCPClient()
        let controls = MicrophoneTool.definitions(client: client, environmentDeviceID: nil)
        let presets = MicrophonePresetTools.definitions(client: client)
        for definition in controls + presets {
            let name = definition.tool.name
            #expect(TrailMCPToolsets.toolset(containing: name) == .locationCamera, "\(name)")
            #expect(TrailSkill.cliCommands[name]?.hasPrefix("trail microphone ") == true, "\(name)")
        }
    }

    @Test("get and set select the device and share one result schema")
    func dispatch() async throws {
        let state = MicrophoneState(
            deviceID: "ios:one",
            supportedSources: ["host", "speech"],
            source: "speech",
            applicationID: "com.example.app",
            injecting: true,
            pending: false,
            permission: "managedBySimulator",
            history: [.init(source: "speech", kind: "started", timestamp: 42)]
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.microphone = { _ in state }
        handlers.setMicrophone = { _, _ in state }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tools = MicrophoneTool.definitions(client: client, environmentDeviceID: "ios:default")
        let get = try #require(tools.first { $0.tool.name == "get_microphone" })
        let set = try #require(tools.first { $0.tool.name == "set_microphone" })

        let change = try await set.handler([
            "deviceId": "ios:one", "source": "speech", "applicationId": "com.example.app", "text": "hello",
        ])
        let read = try await get.handler([:])
        let output = try #require(change.structuredContent)
        let schema = try #require(set.tool.outputSchema)
        #expect(read.structuredContent == output)
        #expect(get.tool.outputSchema == schema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        #expect(output.objectValue?["supportedSources"] == ["host", "speech"])
        #expect(await client.invocations == [
            .setMicrophone(
                deviceID: "ios:one",
                selection: .init(source: "speech", applicationID: "com.example.app", text: "hello")
            ),
            .microphone(deviceID: "ios:default"),
        ])
    }

    @Test("An agent selects a real input, and reads which one plays")
    func hostInput() async throws {
        let selection = MicrophoneSelection(source: "host", applicationID: "com.example.app", input: "built-in")
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.setMicrophone = { deviceID, selection in
            MicrophoneState(
                deviceID: deviceID, supportedSources: ["host"], source: "host", injecting: false, pending: false,
                permission: "authorized", history: [], selection: selection,
                inputs: [.init(id: "built-in", name: "Built-in Microphone")], defaultInput: "built-in"
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tools = MicrophoneTool.definitions(client: client, environmentDeviceID: "ios:default")
        let set = try #require(tools.first { $0.tool.name == "set_microphone" })

        let change = try await set.handler(["source": "host", "applicationId": "com.example.app", "input": "built-in"])

        let output = try #require(change.structuredContent)
        #expect(output.objectValue?["input"] == "built-in")
        #expect(output.objectValue?["inputs"] == [["id": "built-in", "name": "Built-in Microphone"]])
        #expect(output.objectValue?["defaultInput"] == "built-in")
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(set.tool.outputSchema)) == [])
        #expect(await client.invocations == [.setMicrophone(deviceID: "ios:default", selection: selection)])
    }

    @Test("saving and listing a file preset returns its selection without activating it")
    func savedSelection() async throws {
        let selection = MicrophoneSelection(
            source: "file", applicationID: "com.example.app", path: "/tmp/audio.wav", loop: true
        )
        let preset = MicrophonePreset(id: "one", name: "Loop", selection: selection)
        let collection = MicrophonePresetCollection(applicationID: "com.example.app", presets: [preset])
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.saveMicrophonePreset = { _ in collection }
        handlers.microphonePresets = { _ in collection }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tools = MicrophonePresetTools.definitions(client: client)
        let save = try #require(tools.first { $0.tool.name == "save_microphone_preset" })
        let list = try #require(tools.first { $0.tool.name == "list_microphone_presets" })

        let saved = try await save.handler([
            "applicationId": "com.example.app", "source": "file", "presetId": "one", "name": "Loop",
            "path": "/tmp/audio.wav", "loop": true,
        ])
        let listed = try await list.handler(["applicationId": "com.example.app"])
        let output = try #require(saved.structuredContent)
        let schema = try #require(save.tool.outputSchema)
        #expect(listed.structuredContent == output)
        #expect(list.tool.outputSchema == schema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        #expect(await client.invocations == [
            .saveMicrophonePreset(preset), .microphonePresets(applicationID: "com.example.app"),
        ])
    }

    @Test("deleting a preset requires confirmation and targets the named app")
    func deletePreset() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.deleteMicrophonePreset = { _, app in .init(applicationID: app, presets: []) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tools = MicrophonePresetTools.definitions(client: client)
        let delete = try #require(tools.first { $0.tool.name == "delete_microphone_preset" })
        let arguments: [String: Value] = ["applicationId": "com.example.app", "presetId": "one"]
        #expect(TrailMCPHumanInput.requiresConfirmation(toolName: delete.tool.name, arguments: arguments))
        let result = try await delete.handler(arguments)
        #expect(result.structuredContent?.objectValue?["presets"] == .array([]))
        #expect(await client.invocations == [.deleteMicrophonePreset(id: "one", applicationID: "com.example.app")])
    }

    @Test("preset changes are scoped to the app and need no device")
    func observePresets() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeMicrophonePresets = { app in
            AsyncThrowingStream { stream in
                stream.yield(.value(.init(applicationID: app, presets: []), revision: 2))
                stream.finish()
            }
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tool = try #require(WaitForChangeTool.definitions(client: client, environmentDeviceID: nil).first)
        let response = try await tool.handler(["topic": "microphonePresets", "applicationId": "com.example.app"])
        let output = try #require(response.structuredContent?.objectValue)
        #expect(output["revision"] == 2)
        #expect(output["value"]?.objectValue?["applicationId"] == "com.example.app")
    }

    @Test("a read selects nothing and a write needs an explicit source")
    func rejectsInvalidInput() async throws {
        let client = FakeTrailMCPClient()
        let tools = MicrophoneTool.definitions(client: client, environmentDeviceID: "ios:one")
        let get = try #require(tools.first { $0.tool.name == "get_microphone" })
        let set = try #require(tools.first { $0.tool.name == "set_microphone" })
        await #expect(throws: TrailMCPArgumentError.self) { _ = try await get.handler(["source": "host"]) }
        await #expect(throws: TrailMCPArgumentError.self) { _ = try await set.handler([:]) }
        #expect(await client.invocations.isEmpty)
    }

    @Test("waiting for a microphone change returns the selected device's next revision")
    func observe() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.observeMicrophone = { deviceID in
            AsyncThrowingStream { stream in
                let state = MicrophoneState(
                    deviceID: deviceID, supportedSources: ["silence", "file"], source: "file",
                    injecting: true, pending: false, permission: "notDetermined", history: []
                )
                stream.yield(.value(state, revision: 4))
                stream.finish()
            }
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tool = try #require(WaitForChangeTool.definitions(client: client, environmentDeviceID: "ios:one").first)
        let response = try await tool.handler(["topic": "microphone", "sinceRevision": 3])
        let output = try #require(response.structuredContent?.objectValue)
        #expect(output["revision"] == 4)
        #expect(output["changed"] == true)
        #expect(output["value"]?.objectValue?["deviceId"] == "ios:one")
        #expect(output["value"]?.objectValue?["injecting"] == true)
        #expect(await client.invocations.isEmpty)
    }
}
