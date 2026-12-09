import TrailAndroidShared
import TrailRuntime
import TrailTools

package extension AndroidToolsBacking {
    func readClipboard(for context: ToolSessionContext) async throws -> String {
        try validate(context)
        let text = try await context.access.withPlatformConnection(
            as: (any AndroidRunnerClipboardToolsConnection).self,
        ) { connection in
            try await connection.readClipboard()
        }
        try ClipboardContract.validate(text: text)
        return text
    }

    func writeClipboard(
        _ text: String,
        for context: ToolSessionContext,
    ) async throws {
        try validate(context)
        try ClipboardContract.validate(text: text)
        if guardsDeviceChanges {
            try await confirmDeviceChange(
                effect: .clipboardWrite,
                summary: "Replaces the clipboard of this Android device with new text until the Session ends; "
                    + "Trail then puts the previous text back. Content that is not text (an image, a file) "
                    + "cannot be put back.",
                for: context
            )
            // What the device holds now, never a cache: the original to put back. A clipboard Trail
            // cannot read is not overwritten, because it could not come back.
            let before = try await context.access.withPlatformConnection(
                as: (any AndroidRunnerClipboardToolsConnection).self
            ) { connection in
                try await connection.readClipboard()
            }
            try await recordDeviceRestore(.clipboardText, original: AndroidClipboardRestore(text: before), for: context)
        }
        let confirmedByteCount = try await context.access.withPlatformConnection(
            as: (any AndroidRunnerClipboardToolsConnection).self,
        ) { connection in
            try await connection.writeClipboard(text)
        }
        guard confirmedByteCount == text.utf8.count else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Android Runner confirmed a different clipboard byte count.",
                details: [
                    .init(key: "expectedByteCount", value: String(text.utf8.count)),
                    .init(key: "actualByteCount", value: String(confirmedByteCount)),
                ],
            )
        }
    }
}
