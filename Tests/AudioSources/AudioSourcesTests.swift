import Foundation
import os

enum SpeecharaDiagnostics {
    static let audio = Logger(subsystem: "ai.speechara.mac", category: "AudioSourcesTests")
}

private actor CapturedChunks {
    private(set) var chunks: [MixedAudioStreamMixer.Output] = []

    func append(_ chunk: MixedAudioStreamMixer.Output) {
        chunks.append(chunk)
    }
}

@main
struct AudioSourcesTests {
    static func main() async throws {
        precondition(LiveAudioSource(channel: 0) == .system)
        precondition(LiveAudioSource(channel: 1) == .microphone)
        precondition(LiveAudioSource(channel: 2) == nil)

        let mixer = MixedAudioStreamMixer()
        let captured = CapturedChunks()
        await mixer.setOutputHandler { chunk in await captured.append(chunk) }
        await mixer.setSystemEnabled(true)
        await mixer.setMicrophoneEnabled(true)
        await mixer.appendSystemAudio(samples(1_000))
        await mixer.appendMicrophoneAudio(samples(-2_000))
        await mixer.drainRemainingAudio()

        await mixer.setMicrophoneEnabled(false)
        await mixer.appendMicrophoneAudio(samples(-2_000))
        await mixer.appendSystemAudio(samples(1_000))
        await mixer.drainRemainingAudio()

        await mixer.setSystemEnabled(false)
        await mixer.setMicrophoneEnabled(true)
        await mixer.appendMicrophoneAudio(samples(-2_000))
        await mixer.drainRemainingAudio()

        let chunks = await captured.chunks
        precondition(chunks.count == 3)
        check(chunks[0], system: 950, microphone: -2_700)
        check(chunks[1], system: 950, microphone: 0)
        check(chunks[2], system: 0, microphone: -2_700)
        print("Stereo attribution and mono recording passed for overlap, microphone off, and microphone only.")
        await LiveStreamTests.run()
        try await MicrophoneDetectionTests.run()
    }

    private static func samples(_ value: Int16) -> Data {
        Array(repeating: value.littleEndian, count: 1_024).withUnsafeBytes { Data($0) }
    }

    private static func check(_ chunk: MixedAudioStreamMixer.Output, system: Int16, microphone: Int16) {
        precondition(chunk.transcriptionPCM.count == 4_096)
        precondition(chunk.recordingPCM.count == 2_048)
        let expectedStereo = Array(repeating: [system, microphone], count: 1_024).flatMap { $0 }
        let expectedMono = Array(repeating: system + microphone, count: 1_024)
        precondition(readSamples(chunk.transcriptionPCM) == expectedStereo)
        precondition(readSamples(chunk.recordingPCM) == expectedMono)
    }

    private static func readSamples(_ data: Data) -> [Int16] {
        data.withUnsafeBytes { buffer in
            stride(from: 0, to: data.count, by: 2).map { offset in
                Int16(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: Int16.self))
            }
        }
    }
}
