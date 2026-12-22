import Foundation
import OSLog

enum DeepgramTranscriptEvent {
    case interim(DeepgramTranscriptResult)
    case final(DeepgramTranscriptResult)

    var result: DeepgramTranscriptResult {
        switch self {
        case .interim(let result), .final(let result): return result
        }
    }
}

struct DeepgramTranscriptResult: Sendable {
    let transcript: String
    let speechFinal: Bool
    let source: LiveAudioSource
    let start: Date?
    // Absolute capture times. Offsets on the two provider sockets are independent.
    var speechRange: ClosedRange<Date>?
}

@MainActor
final class DeepgramLiveTranscriptionService {
    private enum Frame {
        case audio(Data, Date, Bool?)
        case keepAlive
        case finalize

        var message: URLSessionWebSocketTask.Message {
            switch self {
            case .audio(let data, _, _): return .data(data)
            case .keepAlive: return .string(#"{"type":"KeepAlive"}"#)
            case .finalize: return .string(#"{"type":"Finalize"}"#)
            }
        }

        var bytes: Int {
            if case .audio(let data, _, _) = self { return data.count }
            return 0
        }
    }

    private let route: SpeechRoute
    private let caption: (ProviderCaption) -> Void
    private var confirmedInput = false
    private var handshakeSeconds: Double { route == .standard ? 8 : 24 }
    private let source: LiveAudioSource
    private let query: [URLQueryItem]
    private let now: LiveTranscriptionSession.Clock
    private let makeSocket: () -> DeepgramSocket
    private let opening: () -> Void
    private let opened: () -> Void
    private let result: (DeepgramTranscriptEvent) -> Void
    private let failure: (LiveTranscriptionFailure) -> Void

    private var socket: DeepgramSocket?
    private var openingSince: Date?
    private var retried = false
    private var finishing = false
    private var disconnected = false
    private var gate = LiveAudioGate()
    private(set) var inputGeneration = 0
    private var pending = [Frame]()
    private var pendingBytes = 0
    private var peakPendingBytes = 0
    private var sentAudioMessages = 0
    private var inputBytes = 0
    private var nonemptyResults = 0
    private var lastDiagnostic: Date?
    private static let queueLimit = 512_000 // 16 seconds of 16 kHz mono PCM16
    private var sendingSince: Date?
    private var lastSend = Date.distantPast
    private var lastInput = Date.distantPast
    private var unfinished = false
    private var hasDraft = false
    private var finalizingSince: Date?
    private var sentBytes = 0
    private var timeline = AudioTimeline()
    private var voiceGeneration: Int?
    private var requiresVoiceActivity: Bool { voiceGeneration != nil }

    private var lastFinal: (start: Double, text: String)?
    var closed: Bool { socket == nil }

    init(
        source: LiveAudioSource, id: UUID, language: String,
        route: SpeechRoute, caption: @escaping (ProviderCaption) -> Void,
        now: @escaping LiveTranscriptionSession.Clock,
        makeSocket: @escaping () -> DeepgramSocket,
        opening: @escaping () -> Void,
        opened: @escaping () -> Void,
        result: @escaping (DeepgramTranscriptEvent) -> Void,
        failure: @escaping (LiveTranscriptionFailure) -> Void
    ) {
        self.route = route
        self.caption = caption
        self.source = source
        self.now = now
        self.makeSocket = makeSocket
        self.opening = opening
        self.opened = opened
        self.result = result
        self.failure = failure
        var items = [
            URLQueryItem(name: "speechara_session_id", value: id.uuidString),
            URLQueryItem(name: "model", value: "nova-3"),
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "diarize", value: "false"),
            URLQueryItem(name: "utterances", value: "true"),
            URLQueryItem(name: "vad_events", value: "true"),
            URLQueryItem(name: "endpointing", value: "500"),
        ]
        switch route {
        case .standard: break
        case .fallback: items.append(.init(name: "speechara_ack", value: "1"))
        case .personal(_, let revision, let target):
            items = items.filter { $0.name == "language" || $0.name == "speechara_session_id" }
            items.append(.init(name: "revision", value: String(revision)))
            items.append(.init(name: "target", value: target))
        }
        query = items
    }

    func requireMicrophoneVoiceActivity() {
        if voiceGeneration != inputGeneration { timeline.clearSpeech() }
        voiceGeneration = inputGeneration
    }

    func open() {
        guard !finishing, socket == nil else { return }
        let current = makeSocket()
        socket = current
        openingSince = now()
        opening()
        current.connect(query: query) { [weak self, weak current] event in
            guard let self, let current, self.socket === current else { return }
            self.handle(event)
        }
    }

    private func handle(_ event: DeepgramSocketEvent) {
        switch event {
        case .opened:
            if route == .standard { acknowledge() }
        case .message(let data):
            if openingSince != nil {
                if route != .standard, (try? JSONDecoder().decode([String: Bool].self, from: data))?["ready"] == true {
                    acknowledge()
                }
                return
            }
            if route.provider != nil {
                guard let value = try? JSONDecoder().decode(ProviderCaption.self, from: data) else { return }
                guard confirmedInput else { return }
                if !value.original.isEmpty || !value.interim.isEmpty { retried = false }
                caption(value)
                return
            }
            do {
                try receive(data)
            } catch {
                // A malformed message gives no information about the pending send.
                if sendingSince != nil { disconnected = true } else { recover(.connection) }
            }
        case .closed(let code):
            if code == 4408 || code == 4409 {
                close()
                failure(.limit(code))
            } else if route.provider != nil && (code == 4410 || code == 4411) {
                close()
                failure(code == 4410 ? .providerChanged : .providerRejected)
            } else if finishing {
                close()
            } else if sendingSince != nil {
                // Wait for the transport verdict before deciding whether to replay.
                disconnected = true
            } else {
                recover(.connection)
            }
        case .requestFailed(let error):
            failure(.service(error.localizedDescription))
        }
    }

    private func acknowledge() {
        guard let started = openingSince else { return }
        guard now().timeIntervalSince(started) < handshakeSeconds else { return recover(.timeout) }
        openingSince = nil
        lastSend = now()
        opened()
        flush()
    }

    func process(_ data: Data, speech: Bool? = nil, captured: Date? = nil) {
        guard !finishing, !data.isEmpty else { return }
        lastInput = now()
        inputBytes += data.count
        let packets = gate.process(data, speech: requiresVoiceActivity ? (speech ?? false) : nil)
        guard !packets.isEmpty else { return }
        let bytes = packets.reduce(0) { $0 + $1.count }
        guard pendingBytes + bytes <= Self.queueLimit else {
            SpeecharaDiagnostics.audio.error(
                "STT overflow source=\(self.source.rawValue, privacy: .public) pendingBytes=\(self.pendingBytes) incomingBytes=\(bytes) opening=\(self.openingSince != nil) sending=\(self.sendingSince != nil)"
            )
            failure(.overflow)
            return
        }
        var start = (captured ?? lastInput).addingTimeInterval(-Double(bytes) / 32_000)
        for (index, packet) in packets.enumerated() {
            let voiced = speech.map { $0 && index == packets.count - 1 }
            pending.append(.audio(packet, start, voiced))
            start.addTimeInterval(Double(packet.count) / 32_000)
        }
        pendingBytes += bytes
        peakPendingBytes = max(peakPendingBytes, pendingBytes)
        if socket == nil { open() }
        flush()
    }

    func tick() {
        guard !finishing, socket != nil else { return }
        let time = now()
        if lastDiagnostic.map({ time.timeIntervalSince($0) >= 15 }) ?? true {
            lastDiagnostic = time
            SpeecharaDiagnostics.audio.notice(
                "STT activity source=\(self.source.rawValue, privacy: .public) inputBytes=\(self.inputBytes) sentBytes=\(self.sentBytes) nonemptyResults=\(self.nonemptyResults)"
            )
        }
        if let openingSince {
            if time.timeIntervalSince(openingSince) >= handshakeSeconds { recover(.timeout) }
            return
        }
        if let sendingSince {
            // Acceptance is unknown. Replaying here could duplicate audio.
            if time.timeIntervalSince(sendingSince) >= 8 { failure(.timeout) }
            return
        }
        if let finalizingSince, time.timeIntervalSince(finalizingSince) >= 2 {
            self.finalizingSince = nil
            SpeecharaDiagnostics.audio.warning("No final result for \(self.source.rawValue) after Finalize")
            if !unfinished {
                hasDraft = false
                endTurn()
            }
        }
        if route.provider == nil, unfinished, time.timeIntervalSince(lastInput) >= 0.8, finalizingSince == nil {
            requestFinal()
        } else if time.timeIntervalSince(lastSend) >= 3 {
            pending.append(.keepAlive)
            flush()
        }
    }

    func disable() {
        confirmedInput = false
        inputGeneration += 1
        gate = LiveAudioGate()
        pending.removeAll()
        pendingBytes = 0
        if openingSince != nil || route.provider != nil {
            disconnect()
        } else if unfinished || sendingSince != nil || hasDraft {
            requestFinal()
        }
    }

    private func requestFinal() {
        guard socket != nil, openingSince == nil else { return }
        if finalizingSince == nil || unfinished {
            pending.append(.finalize)
            flush()
        }
    }

    // Send the first block immediately. If the previous send took longer than a
    // capture interval, combine only already waiting PCM. Keep each time anchor
    // for suppressed pauses and retry the original blocks on explicit rejection.
    private func dequeue() -> (frames: [Frame], message: URLSessionWebSocketTask.Message) {
        let first = pending[0]
        guard first.bytes > 0, pending.count > 1 else {
            pending.removeFirst()
            return ([first], first.message)
        }
        // Normally up to 100 ms. During catch-up allow the same 200 ms as the gate's lead-in.
        let budget = pendingBytes >= 32_000 ? 6_400 : 3_200
        var bytes = first.bytes
        var count = 1
        while count < pending.count {
            let next = pending[count].bytes
            guard next > 0, bytes + next <= budget else { break }
            bytes += next
            count += 1
        }
        let frames = Array(pending.prefix(count))
        pending.removeFirst(count)
        guard count > 1 else { return (frames, first.message) }
        var payload = Data(capacity: bytes)
        for case .audio(let data, _, _) in frames { payload.append(data) }
        return (frames, .data(payload))
    }

    private func flush() {
        guard let socket, openingSince == nil, !disconnected,
              sendingSince == nil, !pending.isEmpty else { return }
        let (frames, message) = dequeue()
        let generation = inputGeneration
        sendingSince = now()
        if case .finalize = frames[0] {
            finalizingSince = sendingSince
            unfinished = false
        }
        socket.send(message) { [weak self, weak socket] accepted in
            guard let self, let socket, self.socket === socket else { return }
            self.sent(frames, accepted: accepted, generation: generation)
        }
    }

    private func sent(_ frames: [Frame], accepted: Bool, generation: Int) {
        sendingSince = nil
        if accepted {
            lastSend = now()
            if frames[0].bytes > 0 { sentAudioMessages += 1 }
            for case .audio(let data, let start, let voiced) in frames {
                if generation == inputGeneration, source == .system || voiced == true { confirmedInput = true }
                timeline.append(bytes: data.count, capturedAt: start, voiced: generation == voiceGeneration && voiced == true)
                sentBytes += data.count
                if generation == inputGeneration {
                    pendingBytes -= data.count
                    unfinished = gate.needsTail || hasDraft
                }
            }
        } else if generation == inputGeneration, frames[0].bytes > 0 {
            pending.insert(contentsOf: frames, at: 0)
        }
        if !accepted || disconnected {
            recover(.connection)
        } else {
            flush()
        }
    }

    private func recover(_ reason: LiveTranscriptionFailure) {
        disconnect()
        guard !finishing else { return }
        guard !retried else { return failure(reason) }
        retried = true
        open()
    }

    private func disconnect() {
        let previous = socket
        socket = nil
        previous?.close()
        disconnected = false
        openingSince = nil
        sendingSince = nil
        confirmedInput = false
        timeline = AudioTimeline()
        lastFinal = nil
        finalizingSince = nil
        unfinished = false
        hasDraft = false
    }

    func finish() {
        guard !finishing else { return }
        finishing = true
        inputGeneration += 1
        pending.removeAll()
        pendingBytes = 0
        if route.provider != nil {
            // This protocol has no Finalize command. The meeting drains late deltas on stop.
            if !confirmedInput { close() }
        } else if openingSince != nil || disconnected {
            close()
        } else {
            requestFinal()
        }
        SpeecharaDiagnostics.audio.notice(
            "STT source=\(self.source.rawValue, privacy: .public) sentPCMBytes=\(self.sentBytes) messages=\(self.sentAudioMessages) peakPendingBytes=\(self.peakPendingBytes)"
        )
    }

    func close() {
        disconnect()
        pending.removeAll()
        pendingBytes = 0
    }

    private func endTurn() {
        result(.final(.init(transcript: "", speechFinal: true, source: source, start: nil)))
    }

    private func receive(_ data: Data) throws {
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(DeepgramMessageEnvelope.self, from: data)
        switch envelope.type {
        case "SpeecharaSessionEnded":
            if let code = envelope.code, code == 4408 || code == 4409 {
                close()
                failure(.limit(code))
            }
        case "Error":
            failure(.service(envelope.description ?? envelope.message ?? "Transcription service error."))
        case "UtteranceEnd":
            if finalizingSince != nil { return }
            unfinished = false
            hasDraft = false
            endTurn()
        case "Results":
            let results = try decoder.decode(DeepgramResultsMessage.self, from: data)
            retried = false
            let words = results.channel.alternatives.first?.words
            let start = words?.first?.start ?? results.start
            let end = words?.last?.end ?? results.duration.flatMap { duration in results.start.map { $0 + duration } }
            // A result for pre-roll or a quiet tail alone is not evidence of local speech.
            let confirmed = !requiresVoiceActivity || timeline.hasSpeech(from: start, to: end)
            let transcript = confirmed ? Self.transcript(from: results) : ""
            let final = results.isFinal || results.speechFinal || results.fromFinalize == true
            let endpoint = results.speechFinal || results.fromFinalize == true || (final && finalizingSince != nil && !unfinished)
            if !transcript.isEmpty || endpoint { hasDraft = !final }
            let finalized = finalizingSince != nil && endpoint
            if endpoint {
                finalizingSince = nil
                unfinished = false
            } else if !transcript.isEmpty {
                unfinished = true
            }
            guard !transcript.isEmpty || endpoint else { return }
            if !transcript.isEmpty { nonemptyResults += 1 }
            let value = DeepgramTranscriptResult(
                transcript: transcript, speechFinal: endpoint, source: source,
                start: results.start.flatMap { timeline.date(at: $0) },
                speechRange: speechRange(for: results)
            )
            if final {
                defer { if finishing && finalized { close() } }
                if let start = results.start, !transcript.isEmpty {
                    if lastFinal?.start == start && lastFinal?.text == transcript {
                        if endpoint { endTurn() }
                        return
                    }
                    lastFinal = (start, transcript)
                }
                result(.final(value))
            } else {
                result(.interim(value))
            }
        default: break
        }
    }

    private func speechRange(for results: DeepgramResultsMessage) -> ClosedRange<Date>? {
        let words = results.channel.alternatives.first?.words
        guard let start = words?.first?.start ?? results.start,
              let first = timeline.date(at: start) else { return nil }
        let end = words?.last?.end ?? ((results.start ?? start) + (results.duration ?? 0))
        guard end > start, let last = timeline.date(at: end), last > first else { return nil }
        return first...last
    }

    private static func transcript(from results: DeepgramResultsMessage) -> String {
        guard let alternative = results.channel.alternatives.first else {
            return utteranceTranscript(from: results)
        }

        let transcript = alternative.transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !transcript.isEmpty {
            return transcript
        }

        return utteranceTranscript(from: results)
    }

    private static func utteranceTranscript(from results: DeepgramResultsMessage) -> String {
        guard let utterances = results.utterances, !utterances.isEmpty else {
            return ""
        }

        return utterances
            .compactMap { utterance in
                let transcript = (utterance.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return transcript.isEmpty ? nil : transcript
            }
            .joined(separator: " ")
    }
}

/// Provider offsets exclude suppressed pauses and restart on reconnect.
/// Store an anchor only at discontinuities, using capture time even for queued audio.
private struct AudioTimeline {
    private var anchors: [(offset: Double, time: Date)] = []
    private var bytes = 0
    private var speech = [Range<Int>]()

    mutating func clearSpeech() { speech.removeAll() }

    func hasSpeech(from start: Double?, to end: Double?) -> Bool {
        guard let start else { return false }
        let lower = start * 32_000
        let upper = (end ?? start) * 32_000
        return speech.reversed().contains { interval in
            let first = Double(interval.lowerBound)
            let last = Double(interval.upperBound)
            if upper <= lower { return lower >= first - 6_400 && lower < last }
            return first < upper && last > lower
        }
    }

    mutating func append(bytes count: Int, capturedAt time: Date, voiced: Bool) {
        if voiced {
            if let last = speech.last, last.upperBound == bytes {
                speech[speech.count - 1] = last.lowerBound..<(bytes + count)
            } else {
                speech.append(bytes..<(bytes + count))
            }
        }
        let offset = Double(bytes) / 32_000
        if let predicted = date(at: offset), abs(predicted.timeIntervalSince(time)) < 0.01 {
            bytes += count
            return
        }
        anchors.append((offset, time))
        bytes += count
    }

    func date(at offset: Double) -> Date? {
        guard let anchor = anchors.last(where: { $0.offset <= offset }) else { return nil }
        return anchor.time.addingTimeInterval(offset - anchor.offset)
    }
}

private struct DeepgramMessageEnvelope: Decodable {
    let type: String
    let code: Int?
    let message: String?
    let description: String?
}

private struct DeepgramResultsMessage: Decodable {
    let channel: DeepgramResultsChannel
    let isFinal: Bool
    let speechFinal: Bool
    let fromFinalize: Bool?
    let start: Double?
    let duration: Double?
    let utterances: [DeepgramUtterance]?

    enum CodingKeys: String, CodingKey {
        case channel, start, duration, utterances
        case isFinal = "is_final"
        case speechFinal = "speech_final"
        case fromFinalize = "from_finalize"
    }
}

private struct DeepgramResultsChannel: Decodable {
    let alternatives: [DeepgramTranscriptAlternative]
}

private struct DeepgramTranscriptAlternative: Decodable {
    struct Word: Decodable {
        let start: Double?
        let end: Double?
    }
    let transcript: String?
    let words: [Word]?
}

private struct DeepgramUtterance: Decodable {
    let transcript: String?
}
