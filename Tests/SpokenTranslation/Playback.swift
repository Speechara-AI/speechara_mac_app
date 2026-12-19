import Foundation
import AVFAudio

@main
struct Playback {
    @MainActor static func main() async throws {
        let engine = AVAudioEngine()
        let output = MacTranslationAudio(engine: engine)
        engine.mainMixerNode.outputVolume = 0
        var changes = [Bool]()
        output.onPlaybackChanged = { changes.append($0) }
        let deadline = Task {
            try await Task.sleep(for: .seconds(18))
            print("Timed out waiting for playback")
            exit(1)
        }
        for (language, text) in [("ru", "Проверка перевода."), ("en-US", "Live translation.")] {
            try output.prepare(language: language)
            _ = try SystemAudioCaptureService.currentProcessObjectID()
            for attempt in 1...2 {
                changes.removeAll()
                let start = ProcessInfo.processInfo.systemUptime
                let played = await withCheckedContinuation { result in
                    output.play(text, catchingUp: attempt == 2) { result.resume(returning: $0) }
                }
                let duration = ProcessInfo.processInfo.systemUptime - start
                print(language, attempt, played, duration)
                precondition(changes == [true, false])
                guard played, duration > 0.1 else { exit(1) }
            }
            changes.removeAll()
            output.play(text, catchingUp: false) { _ in preconditionFailure("late completion after stop") }
            while changes.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            output.stop()
            output.stop()
            precondition(changes == [true, false])
        }
        deadline.cancel()
    }
}
