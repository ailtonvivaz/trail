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
            synthesizer.speak(utterance)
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
        isPlaying = false
    }

    private func finished() {
        player = nil
        isPlaying = false
    }
}

extension MicrophonePreview: AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finished() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finished() }
    }
}
