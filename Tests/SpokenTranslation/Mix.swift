import AVFAudio
import Foundation

@main struct MixTests {
    static func main() {
        for rate in [44_100.0, 48_000.0] {
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            buffer.frameLength = 512
            let stereo = buffer.floatChannelData!
            var gain = OriginalAudioGain()
            for target: Float in [0.25, 0, 0.65, 1] {
                let reducing = target < gain.current
                var previous = gain.current
                for block in 0..<34 {
                    for i in 0..<512 {
                        stereo[0][i] = 1
                        stereo[1][i] = -0.5
                    }
                    gain.apply(to: buffer, target: target)
                    for i in 0..<512 {
                        let left = stereo[0][i]
                        precondition(left * -0.5 == stereo[1][i])
                        precondition(reducing ? left <= previous && left >= target : left >= previous && left <= target)
                        precondition(abs(previous - left) < 0.001)
                        previous = left
                    }
                    if block == 4 && reducing { precondition(gain.current == target) }
                }
                precondition(previous == target)
            }
        }

        // No real system audio is opened. A missing device must leave the normal route alone.
        let attempt = DispatchSemaphore(value: 0)
        let failed = DispatchSemaphore(value: 0)
        let mix = OriginalAudioMix(outputUID: {
            attempt.signal()
            throw VoicePlaybackError.outputUnavailable
        }, onFailure: { failed.signal() })
        mix.update(speaking: false, originalVolume: 0.25)
        mix.update(speaking: true, originalVolume: 1)
        precondition(attempt.wait(timeout: .now() + 0.1) == .timedOut)
        mix.update(speaking: true, originalVolume: 0.25)
        precondition(failed.wait(timeout: .now() + 2) == .success)
        precondition(attempt.wait(timeout: .now()) == .success)
        mix.update(speaking: true, originalVolume: 0.5)
        mix.stop()
        precondition(attempt.wait(timeout: .now() + 0.1) == .timedOut)
        print("PASS stereo gain, live changes, soft mute, restoration, bypass and unavailable output")
    }
}
