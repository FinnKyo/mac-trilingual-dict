import AVFoundation

@MainActor
final class AudioPlayer {
    static let shared = AudioPlayer()
    private var player: AVPlayer?
    private var statusObservation: NSKeyValueObservation?
    private var failedObserver: NSObjectProtocol?
    private let synthesizer = AVSpeechSynthesizer()
    /// 每次播放请求的序号：MOJi 发音需要先请求地址，期间又点了别的就以最后一次为准
    private var requestId = 0

    func play(_ source: PronunciationSource) {
        requestId += 1
        let current = requestId
        stop()
        switch source {
        case .url(let url):
            let fallback: (() -> Void)? = url.flatMap { Self.extractAudioWord(from: $0) }.map { word in
                { [weak self] in self?.speak(word, language: "en-US") }
            }
            play(url, requestId: current, onFailure: fallback)
        case .speech(let text, let language):
            speak(text, language: language)
        case .moji(let id, let type, let text):
            Task { @MainActor [weak self] in
                let url = try? await MojiDictService.audioURL(id: id, type: type)
                guard let self, current == self.requestId else { return }
                // 取不到真人发音或播放失败（例如签名链接过期）时失效缓存并退回系统语音
                if let url {
                    self.play(url, requestId: current) { [weak self] in
                        MojiDictService.invalidateAudioCache(id: id, type: type)
                        self?.speak(text, language: "ja-JP")
                    }
                } else {
                    self.speak(text, language: "ja-JP")
                }
            }
        }
    }

    private func play(_ url: URL?, requestId: Int, onFailure: (() -> Void)?) {
        guard let url else {
            onFailure?()
            return
        }
        let item = AVPlayerItem(url: url)
        var handledFailure = false
        let triggerFallback: @MainActor () -> Void = { [weak self] in
            guard let self, !handledFailure, requestId == self.requestId else { return }
            handledFailure = true
            self.clearObservers()
            onFailure?()
        }
        statusObservation = item.observe(\.status, options: [.new]) { item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in triggerFallback() }
        }
        failedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { _ in
            Task { @MainActor in triggerFallback() }
        }
        if player == nil {
            player = AVPlayer(playerItem: item)
        } else {
            player?.replaceCurrentItem(with: item)
        }
        player?.play()
    }

    private func speak(_ text: String, language: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        synthesizer.speak(utterance)
    }

    private func stop() {
        clearObservers()
        player?.pause()
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    private func clearObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        if let obs = failedObserver {
            NotificationCenter.default.removeObserver(obs)
            failedObserver = nil
        }
    }

    private static func extractAudioWord(from url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "audio" })?.value
    }
}
