import AVFoundation
import Foundation
import Observation
import TrailLogging

/// Plays a draft on the Mac: before it is used, or along with the app's recording. Nothing
/// reaches the device.
@MainActor
@Observable
final class MicrophonePreview: NSObject {
    private(set) var isPlaying = false
    /// When the audio started playing, for the player row's position.
    private(set) var startedAt: Date?
    /// A file's length. Speech has none until it is spoken: `spokenFraction` follows it instead.
    private(set) var duration: TimeInterval?
    /// How much of the speech has been spoken, by characters.
    private(set) var spokenFraction = 0.0
    @ObservationIgnored private var spokenLength = 0
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private let logger = TrailLogger(.desktop, "microphone-preview")

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Whether `draft` has something to play.
    static func canPlay(_ draft: DesktopMicrophoneDraft) -> Bool {
        switch draft.source {
        case .speech: !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .file: draft.fileURL != nil
        case .silence, .host: false
        }
    }

    /// Plays `draft`; `delay` lines it up with the silence the device hears first.
    func play(_ draft: DesktopMicrophoneDraft, after delay: Duration = .zero) {
        stop()
        guard delay > .zero else {
            start(draft)
            return
        }
        isPlaying = true
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.start(draft)
        }
    }

    private func start(_ draft: DesktopMicrophoneDraft) {
        switch draft.source {
        case .speech:
            let utterance = AVSpeechUtterance(string: draft.text)
            if let language = draft.language { utterance.voice = AVSpeechSynthesisVoice(language: language) }
            spokenLength = (draft.text as NSString).length
            spokenFraction = 0
            duration = nil
            synthesizer.speak(utterance)
            startedAt = .now
            isPlaying = true
        case .file:
            guard let url = draft.fileURL else { return }
            do {
                let player = try AVAudioPlayer(contentsOf: url)
                player.delegate = self
                player.numberOfLoops = draft.loop ? -1 : 0
                guard player.play() else {
                    isPlaying = false
                    return
                }
                self.player = player
                duration = player.duration
                startedAt = .now
                isPlaying = true
            } catch {
                logger.debug("Could not preview the audio file: \(error: error)")
                isPlaying = false
            }
        case .silence, .host:
            break
        }
    }

    func stop() {
        pending?.cancel()
        pending = nil
        synthesizer.stopSpeaking(at: .immediate)
        player?.stop()
        player = nil
        reset()
    }

    /// The position of what plays, 0 to 1, at `date`.
    func progress(at date: Date) -> Double {
        guard isPlaying, let startedAt else { return 0 }
        guard let duration, duration > 0 else { return spokenFraction }
        let elapsed = date.timeIntervalSince(startedAt)
        return player?.numberOfLoops == -1 ? elapsed.truncatingRemainder(dividingBy: duration) / duration : min(1, elapsed / duration)
    }

    private func spoke(upTo end: Int) {
        guard spokenLength > 0 else { return }
        spokenFraction = min(1, Double(end) / Double(spokenLength))
    }

    private func finished() {
        player = nil
        reset()
    }

    private func reset() {
        isPlaying = false
        startedAt = nil
        duration = nil
        spokenFraction = 0
    }
}

extension MicrophonePreview: AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance
    ) {
        let end = characterRange.location + characterRange.length
        Task { @MainActor in self.spoke(upTo: end) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finished() }
    }
}
