import Foundation

/// Input is mono linear16 at 16 kHz. Keep the original bytes, including the
/// quiet lead-in, so neither gain nor padding from the recording mixer leaks in.
struct LiveAudioGate {
    private static let minimumPower = pow(10.0, -58.5 / 10) * 32768 * 32768
    private var lead = Data()
    private var tail = 0
    var needsTail: Bool { tail > 0 }

    mutating func process(_ pcm: Data, speech: Bool? = nil) -> [Data] {
        guard !pcm.isEmpty else { return [] }
        if speech ?? Self.hasSignal(pcm) {
            tail = 12_800
            defer { lead = Data() }
            return lead.isEmpty ? [pcm] : [lead, pcm]
        }
        if tail > 0 {
            tail -= pcm.count / 2
            return [pcm]
        }
        lead.append(pcm)
        if lead.count > 6_400 { lead.removeFirst(lead.count - 6_400) }
        return []
    }

    private static func hasSignal(_ pcm: Data) -> Bool {
        pcm.withUnsafeBytes { bytes in
            let count = bytes.count / 2
            for start in stride(from: 0, to: count, by: 160) {
                let end = min(start + 160, count)
                var power = 0.0
                for index in start..<end {
                    let sample = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)))
                    power += sample * sample
                }
                if power >= minimumPower * Double(end - start) { return true }
            }
            return false
        }
    }
}

enum LiveTranscriptionFailure: LocalizedError {
    case limit(Int)
    case connection
    case timeout
    case overflow
    case service(String)
    case providerChanged, providerRejected, noMinutes, balanceUnavailable

    var errorDescription: String? {
        switch self {
        case .limit(4408): return "The meeting reached the 150-minute limit."
        case .limit: return "No speech was recognized for three minutes."
        case .providerChanged: return "Speech settings changed. Start listening again."
        case .providerRejected: return "The speech provider rejected the session."
        case .noMinutes: return "No Speechara minutes remain. Check your API key."
        case .balanceUnavailable: return "Could not check Speechara minutes. Listening stopped."
        case .connection: return "The transcription connection was lost."
        case .timeout: return "The transcription connection timed out."
        case .overflow: return "The transcription audio queue is full."
        case .service(let message): return message
        }
    }
}

/// A single meeting owns the speech deadline and both independent streams.
/// All input, transport callbacks and clock ticks are ordered on the main actor.
@MainActor
final class LiveTranscriptionSession {
    typealias Clock = () -> Date
    typealias SocketFactory = @MainActor (LiveAudioSource) -> DeepgramSocket

    private let id: UUID
    private let language: String
    private let makeSocket: SocketFactory?
    private let onCaption: (LiveAudioSource, ProviderCaption) -> Void
    private let balance: () async throws -> Int
    private let onSwitch: (Int?) -> Void
    private var balanceTask: Task<Void, Never>?
    private var balanceDeadline: Task<Void, Never>?
    private var switching = false
    private var remaining: Int?
    private(set) var route: SpeechRoute
    private let now: Clock
    private let started: Date
    private var lastSpeech: Date
    private var streams = [LiveAudioSource: DeepgramLiveTranscriptionService]()
    private var timers = [LiveAudioSource: Task<Void, Never>]()
    private var ready: ((Result<Void, Error>) -> Void)?
    private var stopReason: Error?
    private var stopping: Bool { stopReason != nil }
    private let onEvent: (DeepgramTranscriptEvent) -> Void
    private let onFailure: (LiveTranscriptionFailure) -> Void

    init(
        id: UUID, language: String, now: @escaping Clock = Date.init,
        makeSocket: SocketFactory? = nil,
        route: SpeechRoute = .standard,
        balance: @escaping () async throws -> Int = { throw LiveTranscriptionFailure.balanceUnavailable },
        onSwitch: @escaping (Int?) -> Void = { _ in },
        onCaption: @escaping (LiveAudioSource, ProviderCaption) -> Void = { _, _ in },
        onEvent: @escaping (DeepgramTranscriptEvent) -> Void,
        onFailure: @escaping (LiveTranscriptionFailure) -> Void
    ) {
        self.id = id
        self.language = language
        self.makeSocket = makeSocket
        self.route = route
        self.balance = balance
        self.onSwitch = onSwitch
        self.onCaption = onCaption
        self.now = now
        started = now()
        lastSpeech = started
        self.onEvent = onEvent
        self.onFailure = onFailure
        installStreams()
    }

    private func installStreams() {
        let factory = makeSocket
        let path = route.path
        for source in [LiveAudioSource.system, .microphone] {
            streams[source] = DeepgramLiveTranscriptionService(
                source: source, id: id, language: language, route: route,
                caption: { [weak self] value in
                    guard let self, self.stopping || self.active() else { return }
                    if !(value.original + value.interim).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.lastSpeech = self.now()
                    }
                    self.onCaption(source, value)
                }, now: now,
                makeSocket: { factory?(source) ?? SpeecharaLiveSocket(endpoint: path) },
                opening: { [weak self] in self?.startTimer(for: source) },
                opened: { [weak self] in
                    guard let self, self.active() else { return }
                    if let seconds = self.remaining {
                        self.remaining = nil
                        self.switching = false
                        self.onSwitch(seconds)
                    }
                    self.resolve(.success(()))
                },
                result: { [weak self] event in self?.receive(event) },
                failure: { [weak self] error in self?.streamFailed(error, source: source) }
            )
        }
    }

    private func streamFailed(_ error: LiveTranscriptionFailure, source: LiveAudioSource) {
        guard !stopping else { return }
        guard route.provider != nil, !switching else { return fail(error) }
        switch error {
        case .providerRejected, .connection, .timeout: break
        default: return fail(error)
        }
        // Retire both transports before checking the plan. No buffered PCM crosses payers.
        switching = true
        timers.values.forEach { $0.cancel() }
        timers.removeAll()
        streams.values.forEach { $0.close() }
        streams.removeAll()
        onSwitch(nil)
        balanceDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.fail(.balanceUnavailable)
        }
        balanceTask = Task { [weak self, balance] in
            let seconds = try? await balance()
            guard let self, !Task.isCancelled, self.active() else { return }
            self.balanceDeadline?.cancel()
            guard let seconds else { return self.fail(.balanceUnavailable) }
            guard seconds > 0 else { return self.fail(.noMinutes) }
            self.remaining = seconds
            self.route = .fallback
            self.installStreams()
            self.streams[source]?.open()
        }
    }

    func start(primary: LiveAudioSource) async throws {
        try checkRunning()
        try await withCheckedThrowingContinuation { continuation in
            ready = { continuation.resume(with: $0) }
            streams[primary]?.open()
        }
    }

    func checkRunning() throws {
        if let stopReason { throw stopReason }
    }

    private func resolve(_ result: Result<Void, Error>) {
        let callback = ready
        ready = nil
        callback?(result)
    }

    private func startTimer(for source: LiveAudioSource) {
        timers[source]?.cancel()
        timers[source] = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.tick(source)
            }
        }
    }

    func tick(_ source: LiveAudioSource) {
        guard active() else { return }
        streams[source]?.tick()
    }

    private func active() -> Bool {
        guard !stopping else { return false }
        let durationLimit = started.addingTimeInterval(150 * 60)
        let silenceLimit = lastSpeech.addingTimeInterval(180)
        if now() >= min(durationLimit, silenceLimit) {
            fail(.limit(durationLimit <= silenceLimit ? 4408 : 4409))
            return false
        }
        return true
    }

    private func receive(_ event: DeepgramTranscriptEvent) {
        if !stopping {
            guard active() else { return }
            if !event.result.transcript.isEmpty { lastSpeech = now() }
        }
        onEvent(event)
    }

    /// A disabled input invalidates callbacks already queued by the capture device.
    func input(_ source: LiveAudioSource, enabled: Bool) -> (@Sendable (Data) -> Void)? {
        guard let receive = receiver(source, enabled: enabled) else { return nil }
        return { data in receive(data, nil, nil) }
    }

    func microphoneInput(enabled: Bool) -> (@Sendable (Data, Bool, Date) -> Void)? {
        guard let receive = receiver(.microphone, enabled: enabled) else { return nil }
        streams[.microphone]?.requireMicrophoneVoiceActivity()
        return { data, speech, captured in receive(data, speech, captured) }
    }

    private func receiver(_ source: LiveAudioSource, enabled: Bool) -> (@Sendable (Data, Bool?, Date?) -> Void)? {
        guard let stream = streams[source], !stopping else { return nil }
        guard enabled else {
            stream.disable()
            return nil
        }
        let generation = stream.inputGeneration
        return { [weak self, weak stream] data, speech, captured in
            DispatchQueue.main.async {
                guard let self, let stream, self.streams[source] === stream, !self.switching, generation == stream.inputGeneration, self.active() else { return }
                stream.process(data, speech: speech, captured: captured)
            }
        }
    }

    private func fail(_ error: LiveTranscriptionFailure) {
        guard !stopping else { return }
        let starting = ready != nil
        beginStop(error)
        if !starting { onFailure(error) }
    }

    func beginStop(_ error: Error = CancellationError()) {
        guard !stopping else { return }
        stopReason = error
        balanceTask?.cancel()
        balanceDeadline?.cancel()
        timers.values.forEach { $0.cancel() }
        timers.removeAll()
        resolve(.failure(error))
        for stream in streams.values { stream.finish() }
    }

    func stop() async {
        beginStop()
        // Finalize may not return a result when the provider has no buffered speech.
        for _ in 0..<30 {
            if streams.values.allSatisfy({ $0.closed }) || Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        for stream in streams.values { stream.close() }
    }
}
