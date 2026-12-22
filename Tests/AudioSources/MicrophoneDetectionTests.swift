import AVFAudio
import Foundation

// Exercises the on-device fallback without a microphone, speakers or an account.
private final class Verdicts: @unchecked Sendable {
    var frames = 0
    var background = 0
    var voiced = 0
    func record(_ audio: Data, speech: Bool) {
        if speech {
            if frames < 16_000 { background += 1 }
            else { voiced += 1 }
        }
        frames += audio.count / 2
    }
}

enum MicrophoneDetectionTests {
    @MainActor static func run() async throws {
        let deadline = Task {
            try await Task.sleep(for: .seconds(45))
            print("Speech classification timed out")
            exit(1)
        }
        for (lang, text) in [("en-US", "I have a question about the meeting."), ("ru", "Да, у меня есть вопрос по проекту.")] {
            let speaker = AVSpeechSynthesizer()
            let phrase = AVSpeechUtterance(string: text)
            phrase.voice = AVSpeechSynthesisVoice(language: lang)
            let encoder = AudioChunkEncoder()
            let audio: Data = await withCheckedContinuation { continuation in
                var result = Data()
                speaker.write(phrase) { buffer in
                    if let b = buffer as? AVAudioPCMBuffer, b.frameLength > 0 {
                        if let converted = try? encoder.encode(pcmBuffer: b) { result.append(converted) }
                    } else {
                        continuation.resume(returning: result)
                    }
                }
            }
            let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
            let queue = DispatchQueue(label: "speechara.test.mic")
            let verdicts = Verdicts()
            let classifier = try MicrophoneSpeechClassifier(format: format, queue: queue) { data, speech, _ in
                verdicts.record(data, speech: speech)
            }
            var input = (0..<24000).map { i -> Int16 in
                let phase = 2 * Double.pi * 60 * Double(i) / 16000
                return Int16(150 * sin(phase) + 60 * sin(2 * phase) + 42 * sin(6 * phase))
            }.withUnsafeBytes { Data($0) }
            input.append(audio)
            input.append(Data(count: 32000))
            for i in stride(from: 0, to: input.count - 319, by: 320) {
                let chunk = input.subdata(in: i..<(i + 320))
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160)!
                buffer.frameLength = 160
                chunk.copyBytes(to: buffer.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: UInt8.self), count: 320)
                try queue.sync { try classifier.process(buffer, encoded: chunk) }
                try await Task.sleep(for: .milliseconds(5))
            }
            try await Task.sleep(for: .milliseconds(300))
            let ok = queue.sync {
                print(lang, "background positives", verdicts.background, "voiced frames", verdicts.voiced, "processed samples", verdicts.frames)
                return verdicts.background == 0 && verdicts.voiced > 0 && verdicts.frames > 24000
            }
            guard ok else { exit(1) }
            _ = speaker
        }
        deadline.cancel()
    }
}
