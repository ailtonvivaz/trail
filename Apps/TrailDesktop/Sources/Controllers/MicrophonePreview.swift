import AVFoundation
import Foundation
import Observation
import TrailLogging

/// Plays a draft on the Mac before it is used: the speech in its language, or the file. Nothing
/// reaches the device.
@MainActor
@Observable
final class MicrophonePreview: NSObject {
    private(set) var isPlaying = false
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var player: AVAudioPlayer?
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

    func play(_ draft: DesktopMicrophoneDraft) {
        stop()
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
                guard player.play() else { return }
                self.player = player
                isPlaying = true
            } catch {
                logger.debug("Could not preview the audio file: \(error: error)")
            }
        case .silence, .host:
            break
        }
    }

    func stop() {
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
