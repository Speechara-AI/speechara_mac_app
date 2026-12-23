import AVFAudio
import Foundation

@MainActor
protocol TranslationAudioOutput: AnyObject {
    func prepare(language: String) throws
    func play(_ text: String, catchingUp: Bool, completion: @escaping (Bool) -> Void)
    func stop()
}

enum VoicePlaybackError: Error {
    case missingVoice
    case outputUnavailable
}

/// Only turns closed during this listening interval are eligible for playback.
/// A restored meeting, a preview and a repeated final must never start speech.
@MainActor
final class SpokenTranslation {
    private struct Line {
        let text: String
        let closedAt: TimeInterval
    }

    private let output: TranslationAudioOutput
    private let now: () -> TimeInterval
    private let wait: (Duration) async throws -> Void
    private var awaiting = [UUID: TimeInterval]()
    private var queue = [Line]()
    private var active: UUID?
    private var watchdog: Task<Void, Never>?
    private var ready = false
    private var running = false
    var onFailure: ((VoicePlaybackError) -> Void)?
    var onSkip: (() -> Void)?

    // Bound how far behind the speaker queued speech can start. Subtitles retain every line.
    static let maxLag: TimeInterval = 8

    init(
        output: TranslationAudioOutput,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wait: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.wait = wait
        self.output = output
        self.now = now
    }

    func prepare(language: String) {
        stop()
        do {
            try output.prepare(language: language)
            ready = true
        } catch {
            fail(error as? VoicePlaybackError ?? .outputUnavailable)
        }
    }

    func start(excludesOwnAudio: Bool) {
        guard ready else { return }
        guard excludesOwnAudio else { return fail(.outputUnavailable) }
        running = true
    }

    func stop() {
        running = false
        ready = false
        active = nil
        watchdog?.cancel()
        watchdog = nil
        awaiting.removeAll()
        queue.removeAll()
        output.stop()
    }

    func closed(_ id: UUID, source: LiveAudioSource) {
        guard running, source == .system else { return }
        let time = now()
        awaiting = awaiting.filter { time - $0.value <= Self.maxLag }
        awaiting[id] = time
    }

    func translated(_ id: UUID, text: String) {
        guard running, !text.isEmpty, let time = awaiting.removeValue(forKey: id) else { return }
        queue.append(Line(text: text, closedAt: time))
        playNext()
    }

    private func playNext() {
        let time = now()
        let count = queue.count
        queue.removeAll { time - $0.closedAt > Self.maxLag }
        if count != queue.count { onSkip?() }
        guard running, active == nil, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        let token = UUID()
        active = token
        // Allow long utterances to play while bounding a lost synthesizer/player callback.
        let timeout = 8 + Double(next.text.count) * 0.5
        watchdog = Task { [weak self, wait] in
            do { try await wait(.seconds(timeout)) } catch { return }
            self?.finished(token, success: false)
        }
        output.play(next.text, catchingUp: !queue.isEmpty || time - next.closedAt > 2) { [weak self] success in
            self?.finished(token, success: success)
        }
    }

    private func finished(_ token: UUID, success: Bool) {
        guard active == token else { return }
        watchdog?.cancel()
        active = nil
        guard success else { return fail(.outputUnavailable) }
        playNext()
    }

    private func fail(_ error: VoicePlaybackError) {
        stop()
        onFailure?(error)
    }
}

extension AVAudioPlayerNode {
    func connectForDubbing(to engine: AVAudioEngine, format: AVAudioFormat) throws {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            try engine.connectNode(self, to: engine.mainMixerNode, format: format)
            return
        }
        #endif
        engine.connect(self, to: engine.mainMixerNode, format: format)
    }

    func startDubbingIfNeeded() throws {
        guard !isPlaying else { return }
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            try playAudio()
            return
        }
        #endif
        play()
    }
}

/// Render PCM inside Speechara so the system audio tap can exclude our process.
@MainActor
final class MacTranslationAudio: TranslationAudioOutput {
    var onPlaybackChanged: ((Bool) -> Void)?
    private var playing = false {
        didSet { if playing != oldValue { onPlaybackChanged?(playing) } }
    }
    private let engine: AVAudioEngine
    private let player = AVAudioPlayerNode()
    private var voice: AVSpeechSynthesisVoice?
    private var synth: AVSpeechSynthesizer?
    private var lastBuffer: AVAudioPCMBuffer?
    private var format: AVAudioFormat?
    private var playbackID: UUID?
    private var completion: ((Bool) -> Void)?

    init(engine: AVAudioEngine = AVAudioEngine()) {
        self.engine = engine
        engine.attach(player)
    }

    static func voice(for code: String) -> AVSpeechSynthesisVoice? {
        let tag = ["zh-Hans": "zh-CN", "zh-Hant": "zh-TW", "no": "nb-NO"][code] ?? code
        let base = String(tag.prefix(while: { $0 != "-" }))
        for candidate in [tag, base] {
            if let voice = AVSpeechSynthesisVoice(language: candidate),
               voice.language.split(separator: "-").first == Substring(base) {
                return voice
            }
        }
        return nil
    }

    func prepare(language: String) throws {
        guard let selected = Self.voice(for: language) else { throw VoicePlaybackError.missingVoice }
        voice = selected
        // Register our output process with Core Audio before constructing the global tap.
        guard engine.outputNode.outputFormat(forBus: 0).sampleRate > 0 else {
            throw VoicePlaybackError.outputUnavailable
        }
        _ = engine.mainMixerNode
        engine.prepare()
        try engine.start()
    }

    func play(_ text: String, catchingUp: Bool, completion: @escaping (Bool) -> Void) {
        let id = UUID()
        playbackID = id
        self.completion = completion
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * (catchingUp ? 1.18 : 1.05)
        let synthesizer = AVSpeechSynthesizer()
        synth = synthesizer
        synthesizer.write(utterance) { [weak self] buffer in
            DispatchQueue.main.async {
                guard let self, self.playbackID == id else { return }
                do {
                    try self.consume(buffer as? AVAudioPCMBuffer, id: id)
                } catch {
                    self.finish(id, false)
                }
            }
        }
    }

    private func consume(_ buffer: AVAudioPCMBuffer?, id: UUID) throws {
        guard let buffer, engine.isRunning else { return finish(id, false) }
        if buffer.frameLength == 0 {
            guard let lastBuffer else { return finish(id, false) }
            self.lastBuffer = nil
            player.scheduleBuffer(lastBuffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                DispatchQueue.main.async { self?.finish(id, true) }
            }
            try player.startDubbingIfNeeded()
            playing = true
            return
        }
        if format == nil {
            guard buffer.format.commonFormat == .pcmFormatFloat32 else { return finish(id, false) }
            try player.connectForDubbing(to: engine, format: buffer.format)
            format = buffer.format
        }
        guard format == buffer.format else { return finish(id, false) }
        // Hold one buffer so the end callback tracks actual playback, not synthesis.
        if let lastBuffer {
            player.scheduleBuffer(lastBuffer)
            try player.startDubbingIfNeeded()
            playing = true
        }
        lastBuffer = buffer
    }

    private func finish(_ id: UUID, _ success: Bool) {
        guard playbackID == id else { return }
        playbackID = nil
        playing = false
        let callback = completion
        completion = nil
        synth = nil
        callback?(success)
    }

    func stop() {
        playbackID = nil
        completion = nil
        synth?.stopSpeaking(at: .immediate)
        synth = nil
        lastBuffer = nil
        player.stop()
        playing = false
        engine.stop()
        if format != nil { engine.disconnectNodeOutput(player) }
        format = nil
        voice = nil
    }
}
