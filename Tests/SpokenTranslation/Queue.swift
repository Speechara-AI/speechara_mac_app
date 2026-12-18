import Foundation

@MainActor
private final class Output: TranslationAudioOutput {
    var lines = [String]()
    var speeds = [Bool]()
    var callbacks = [(Bool) -> Void]()
    var stopped = 0

    func prepare(language: String) throws {
        if language == "missing" { throw VoicePlaybackError.missingVoice }
    }

    func play(_ text: String, catchingUp: Bool, completion: @escaping (Bool) -> Void) {
        lines.append(text)
        speeds.append(catchingUp)
        callbacks.append(completion)
    }

    func stop() { stopped += 1 }
}

@main
struct QueueTests {
    @MainActor static func main() async {
        let out = Output()
        var clock = 0.0
        var errors = [VoicePlaybackError]()
        var skips = 0
        let voice = SpokenTranslation(output: out, now: { clock })
        voice.onFailure = { errors.append($0) }
        voice.onSkip = { skips += 1 }
        func send(_ text: String, source: LiveAudioSource = .system) {
            let id = UUID()
            voice.closed(id, source: source)
            voice.translated(id, text: text)
        }
        send("off")
        voice.prepare(language: "ru")
        send("not listening")
        voice.start(excludesOwnAudio: true)
        send("me", source: .microphone)
        voice.translated(UUID(), text: "restored")
        let first = UUID()
        voice.closed(first, source: .system)
        voice.translated(first, text: "")
        precondition(out.lines.isEmpty)
        voice.translated(first, text: "one")
        voice.translated(first, text: "same turn, server retry")
        send("one")
        precondition(out.lines == ["one"])
        clock = 3
        out.callbacks[0](true)
        precondition(out.lines == ["one", "one"] && out.speeds == [false, true])
        send("delayed")
        clock += SpokenTranslation.maxLag + 1
        send("current")
        out.callbacks[1](true)
        precondition(out.lines.last == "current" && out.lines.count == 3 && skips == 1)

        let pending = UUID()
        voice.closed(pending, source: .system)
        send("queued before mute")
        let stops = out.stopped
        voice.stop()
        precondition(out.stopped == stops + 1)
        voice.prepare(language: "en")
        voice.start(excludesOwnAudio: true)
        voice.translated(pending, text: "late")
        send("new")
        out.callbacks[2](false)
        precondition(errors.isEmpty && out.lines.count == 4 && out.lines.last == "new")
        out.callbacks[3](false)
        send("after failure")
        precondition(errors == [.outputUnavailable] && out.lines.count == 4)
        voice.prepare(language: "missing")
        voice.start(excludesOwnAudio: true)
        send("no voice")
        voice.prepare(language: "ru")
        voice.start(excludesOwnAudio: false)
        send("would loop")
        precondition(errors == [.outputUnavailable, .missingVoice, .outputUnavailable] && out.lines.count == 4)

        let timeout = SpokenTranslation(output: out, wait: { duration in
            precondition(duration > .zero)
        })
        timeout.onFailure = { errors.append($0) }
        timeout.prepare(language: "ru")
        timeout.start(excludesOwnAudio: true)
        let lost = UUID()
        timeout.closed(lost, source: .system)
        timeout.translated(lost, text: "lost completion")
        for _ in 0..<100 where errors.count < 4 { await Task.yield() }
        precondition(errors.count == 4 && errors.last == .outputUnavailable)
        out.callbacks[4](true)
        voice.prepare(language: "ru")
        voice.start(excludesOwnAudio: true)
        send("recovered")
        precondition(out.lines.count == 6 && out.lines.last == "recovered")
        out.callbacks[5](true)
        voice.stop()
        print("PASS voice routing, deduplication, lag, mute, restart, failure, feedback, timeout and recovery")
    }
}
