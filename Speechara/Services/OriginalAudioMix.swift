import AVFAudio
import CoreAudio
import Foundation

/// Gain is applied only to the local copy, never to the transcription/recording tap.
struct OriginalAudioGain {
    private(set) var current: Float = 1

    mutating func apply(to buffer: AVAudioPCMBuffer, target: Float) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let count = Int(buffer.format.channelCount)
        // Faster attack than release so pauses between words don't pump the volume.
        let step = Float(1 / (buffer.format.sampleRate * (target < current ? 0.045 : 0.32)))
        for frame in 0..<frames {
            current = current < target ? min(target, current + step) : max(target, current - step)
            for channel in 0..<count {
                channels[channel][frame] *= current
            }
        }
    }
}

/// Owner and audio callbacks run on one serial queue. Never write a hardware volume or mute setting.
/// The private tap silences native playback only for as long as Core Audio is reading it.
final class OriginalAudioMix: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Speechara.OriginalMix", qos: .userInitiated)
    private var capture: SystemAudioCaptureService?
    private var player: OriginalAudioPlayer?
    private var timer: DispatchSourceTimer?
    private var releaseAt: TimeInterval?
    private var target: Float = 1
    private var failed = false
    private let outputUID: () throws -> String
    private let onFailure: @Sendable () -> Void

    init(outputUID: @escaping () throws -> String = OriginalAudioMix.defaultOutput,
         onFailure: @escaping @Sendable () -> Void) {
        self.outputUID = outputUID
        self.onFailure = onFailure
    }

    func update(speaking: Bool, originalVolume: Double) {
        queue.async { [self] in
            guard !failed else { return }
            target = speaking ? Float(max(0, min(1, originalVolume))) : 1
            if target == 1 {
                // Keep the route through short pauses, then switch back to native playback.
                if capture != nil && releaseAt == nil { releaseAt = Self.now + 1.2 }
                return
            }
            releaseAt = nil
            guard capture == nil else { return }
            do {
                let output = try outputUID()
                let capture = SystemAudioCaptureService()
                self.capture = capture
                try capture.startMonitor(deviceUID: output, queue: queue) { [weak self, weak capture] buffer, age in
                    guard let self, let capture, capture === self.capture else { return }
                    do {
                        guard age < 0.15 else { throw VoicePlaybackError.outputUnavailable }
                        guard let player = self.player else { throw VoicePlaybackError.outputUnavailable }
                        try player.play(buffer, target: self.target, now: Self.now, queue: self.queue)
                    } catch {
                        self.fail(error)
                    }
                } prepare: { [weak self] format in
                    self?.player = try OriginalAudioPlayer(input: format, now: Self.now)
                }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                self.timer = timer
                timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200))
                timer.setEventHandler { [weak self] in self?.check(output: output) }
                timer.resume()
            } catch {
                fail(error)
            }
        }
    }

    func stop() {
        queue.async { [self] in close() }
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func check(output: String) {
        guard capture != nil else { return }
        if let releaseAt, Self.now >= releaseAt { return close() }
        guard let player, player.healthy(now: Self.now),
              (try? outputUID()) == output else {
            return fail(VoicePlaybackError.outputUnavailable)
        }
    }

    private func fail(_ error: Error) {
        SpeecharaDiagnostics.audio.error("Original audio mix disabled: \(error.localizedDescription)")
        failed = true
        close()
        onFailure()
    }

    private func close() {
        timer?.cancel()
        timer = nil
        capture?.stopMonitor()
        capture = nil
        player?.stop()
        player = nil
        releaseAt = nil
    }

    deinit {
        timer?.cancel()
        capture?.stopMonitor()
        player?.stop()
    }

    static func defaultOutput() throws -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { throw VoicePlaybackError.outputUnavailable }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout.size(ofValue: uid))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr,
              let uid else { throw VoicePlaybackError.outputUnavailable }
        return uid.takeRetainedValue() as String
    }
}

private final class OriginalAudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let converter: AVAudioConverter
    private var gain = OriginalAudioGain()
    private var pending: TimeInterval = 0
    private var lastInput: TimeInterval
    private var lastOutput: TimeInterval

    init(input: AVAudioFormat, now: TimeInterval) throws {
        guard input.sampleRate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: input.sampleRate,
                                                                channels: input.channelCount),
              let converter = AVAudioConverter(from: input, to: format) else {
            throw VoicePlaybackError.outputUnavailable
        }
        self.format = format
        self.converter = converter
        lastInput = now
        lastOutput = now
        engine.attach(node)
        guard engine.outputNode.outputFormat(forBus: 0).sampleRate > 0 else {
            throw VoicePlaybackError.outputUnavailable
        }
        try node.connectForDubbing(to: engine, format: format)
        try engine.start()
    }

    func play(_ input: AVAudioPCMBuffer, target: Float, now: TimeInterval, queue: DispatchQueue) throws {
        guard engine.isRunning, pending < 0.2, input.format == converter.inputFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength) else {
            throw VoicePlaybackError.outputUnavailable
        }
        try converter.convert(to: buffer, from: input)
        guard buffer.frameLength > 0 else { throw VoicePlaybackError.outputUnavailable }
        gain.apply(to: buffer, target: target)
        let length = Double(buffer.frameLength) / format.sampleRate
        lastInput = now
        pending += length
        node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            queue.async { [weak self] in
                self?.pending -= length
                self?.lastOutput = ProcessInfo.processInfo.systemUptime
            }
        }
        if pending >= 0.02 { try node.startDubbingIfNeeded() }
    }

    func healthy(now: TimeInterval) -> Bool {
        engine.isRunning && now - lastInput < 0.5 && now - lastOutput < 0.5
    }

    func stop() {
        node.stop()
        engine.stop()
    }
}
