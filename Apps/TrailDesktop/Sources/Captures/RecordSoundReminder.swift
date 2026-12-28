import AppKit
import Foundation
import TrailClient

/// The reminder shown when a Recording starts with the device's screen reader on and its sound off: a system
/// alert (a sheet on the window) with the "Record Device Sound" setting as a small switch, its note, the
/// native "Don't ask again" box and Record / Cancel. Turning the switch on is the gesture that makes macOS ask
/// for System Audio Recording and keeps the setting on; the box only counts while the switch stays off.
@MainActor
enum RecordSoundReminder {
    /// What the person chose when they pressed Record.
    struct Choice: Equatable {
        /// The switch was turned on: the setting turns on and the video records with sound.
        let turnsSoundOn: Bool
        /// The box was ticked with the switch off: the reminder never shows again.
        let silencesReminder: Bool
    }

    /// Nil when the person cancelled.
    static func ask(readerName: String, window: NSWindow?) async -> Choice? {
        let alert = NSAlert()
        alert.messageText = String(localized: "recording.sound_alert.title \(readerName)")
        alert.addButton(withTitle: String(localized: "recording.sound_alert.record"))
        alert.addButton(withTitle: String(localized: "action.cancel"))
        let soundSwitch = NSSwitch()
        soundSwitch.controlSize = .small
        soundSwitch.state = .off
        let label = NSTextField(labelWithString: String(localized: "settings.general.recording.device_sound"))
        let row = NSStackView(views: [label, soundSwitch])
        row.orientation = .horizontal
        row.distribution = .equalSpacing
        row.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        let caption = NSTextField(wrappingLabelWithString: String(localized: "recording.sound_alert.caption"))
        caption.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        caption.textColor = .secondaryLabelColor
        let column = NSStackView(views: [row, caption])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        column.frame = NSRect(x: 0, y: 0, width: 260, height: 44)
        alert.accessoryView = column
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "recording.sound_alert.dont_ask_again")
        alignAccessory(column, row: row, in: alert)

        let target = SwitchTarget()
        target.checkbox = alert.suppressionButton
        soundSwitch.target = target
        soundSwitch.action = #selector(SwitchTarget.changed(_:))

        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } else {
            response = alert.runModal()
        }
        withExtendedLifetime(target) {}
        guard response == .alertFirstButtonReturn else { return nil }
        let on = soundSwitch.state == .on
        return Choice(turnsSoundOn: on, silencesReminder: !on && alert.suppressionButton?.state == .on)
    }

    /// The row spans the content: label under the text's leading edge, switch ending where the buttons end.
    private static func alignAccessory(_ accessory: NSStackView, row: NSStackView, in alert: NSAlert) {
        alert.layout()
        guard let content = alert.window.contentView,
              let first = alert.buttons.first, let last = alert.buttons.last
        else { return }
        let leading = min(first.frame.minX, last.frame.minX)
        let trailing = max(first.frame.maxX, last.frame.maxX)
        let title = content.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == alert.messageText }
        let start = title.map { $0.frame.minX } ?? leading
        accessory.frame.size.width = trailing - start
        alert.layout()
        let rowX = accessory.convert(NSPoint.zero, to: content).x
        // The alert's own text draws 3 pt inside its frame; plain labels do not.
        let shift = max(start - rowX, 0) + 3
        accessory.edgeInsets = NSEdgeInsets(top: 0, left: shift, bottom: 0, right: 0)
        accessory.frame.size.width = trailing - rowX
        row.frame.size.width = trailing - rowX - shift
        alert.layout()
    }

    /// Keeps "Don't ask again" usable only while the switch stays off.
    private final class SwitchTarget: NSObject {
        weak var checkbox: NSButton?

        @objc func changed(_ sender: NSSwitch) {
            checkbox?.isEnabled = sender.state == .off
            if sender.state == .on { checkbox?.state = .off }
        }
    }
}

private struct ReminderReadTimeout: Error {}

extension DesktopAppState {
    private static let readerReadTimeout: Duration = .milliseconds(1_500)

    /// Called before a video recording starts (Record pill, menu, Captures window). True: go on recording.
    /// Shows the reminder only with the device's screen reader on, the setting off and the reminder not silenced;
    /// the reader's state is read from the daemon at that moment. A failed read goes on without asking (debug-logged).
    func confirmRecordingSound(deviceID: String) async -> Bool {
        let capture = settings.captureSettings
        guard !capture.recordsDeviceSound, !capture.soundReminderSuppressed,
              let readerService = service as? any DesktopScreenReaderServicing,
              let platform = devices.first(where: { $0.id == deviceID })?.platform
        else { return true }
        let reader: ScreenReaderState
        do {
            // A read that hangs must not hold the Record button: past the bound the video records without asking.
            reader = try await withThrowingTaskGroup(of: ScreenReaderState?.self) { group in
                group.addTask { try await readerService.screenReaderState(deviceID: deviceID, enabled: nil).state }
                group.addTask {
                    try await Task.sleep(for: Self.readerReadTimeout)
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let state = first else {
                    throw ReminderReadTimeout()
                }
                return state
            }
        } catch is ReminderReadTimeout {
            DesktopLog.runtime.debug("Recording sound reminder skipped: screen reader read timed out")
            return true
        } catch {
            DesktopLog.runtime.debug("Recording sound reminder skipped: screen reader unreadable code=\(error: error)")
            return true
        }
        guard reader.enabled, reader.reader != .simulated else { return true }
        let name = String(
            localized: reader.variant == .samsung ? "screen_reader.name.talkback_samsung" : platform.screenReaderName
        )
        let window = NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
        guard let choice = await RecordSoundReminder.ask(readerName: name, window: window) else { return false }
        do {
            if choice.turnsSoundOn {
                try await settings.changeCaptureSettings(recordsDeviceSound: true, soundReminderSuppressed: nil)
            } else if choice.silencesReminder {
                try await settings.changeCaptureSettings(recordsDeviceSound: nil, soundReminderSuppressed: true)
            }
        } catch {
            // The video still records: the person asked to record; the setting did not change.
            DesktopLog.runtime.debug("Recording sound reminder change failed code=\(error: error)")
        }
        return true
    }
}
