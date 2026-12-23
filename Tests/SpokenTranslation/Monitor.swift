// Appended to a private copy of OriginalAudioMix by test_voice.sh.
// The test tap targets this process alone and the mixer's output is silent.
extension OriginalAudioMix {
    func verify(active: Bool, target: Float) {
        queue.sync {
            precondition((capture != nil) == active)
            precondition((player != nil) == active)
            precondition(!failed && self.target == target)
        }
    }

    func simulateLostOutput() {
        queue.sync { player?.stop() }
    }
}

@main struct MonitorCheck {
    static func main() throws {
        let engine = AVAudioEngine()
        _ = engine.mainMixerNode
        try engine.start()
        defer { engine.stop() }
        let failure = DispatchSemaphore(value: 0)
        let mix = OriginalAudioMix { failure.signal() }
        mix.update(speaking: true, originalVolume: 1)
        mix.verify(active: false, target: 1)
        mix.update(speaking: true, originalVolume: 0.25)
        mix.verify(active: true, target: 0.25)
        Thread.sleep(forTimeInterval: 0.8)
        mix.update(speaking: true, originalVolume: 0)
        mix.verify(active: true, target: 0)

        // A new phrase cancels the pending close. A longer pause returns to the native route.
        mix.update(speaking: false, originalVolume: 0)
        mix.verify(active: true, target: 1)
        Thread.sleep(forTimeInterval: 0.5)
        mix.update(speaking: true, originalVolume: 0.4)
        Thread.sleep(forTimeInterval: 1)
        mix.verify(active: true, target: 0.4)
        mix.update(speaking: false, originalVolume: 0.4)
        Thread.sleep(forTimeInterval: 1.6)
        mix.verify(active: false, target: 1)

        mix.update(speaking: true, originalVolume: 0.1)
        mix.verify(active: true, target: 0.1)
        mix.simulateLostOutput()
        precondition(failure.wait(timeout: .now() + 1) == .success)
        let retry = OriginalAudioMix { failure.signal() }
        retry.update(speaking: true, originalVolume: 0.1)
        retry.verify(active: true, target: 0.1)
        retry.stop()
        retry.verify(active: false, target: 0.1)
        print("PASS isolated monitor, bypass, reentry, volume, release, stalled engine, retry, shutdown")
    }
}
