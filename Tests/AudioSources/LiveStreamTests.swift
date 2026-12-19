import AVFAudio
import Foundation

// No credentials or external connections in the packet tests.
actor SpeecharaBackendProxyService {
    func makeWebSocketRequest(path: String, queryItems: [URLQueryItem]) async throws -> URLRequest {
        fatalError("Unexpected network access")
    }
}

private let keepAlive = #"{"type":"KeepAlive"}"#
private let finalize = #"{"type":"Finalize"}"#

private func pcm(_ value: Int16, _ count: Int = 1600) -> Data {
    Array(repeating: value.littleEndian, count: count).withUnsafeBytes { Data($0) }
}

@MainActor
private final class Socket: DeepgramSocket {
    let source: LiveAudioSource
    let immediate: Bool
    var query = [String: String]()
    var emit: @MainActor (DeepgramSocketEvent) -> Void = { _ in }
    var binary = [Data]()
    var controls = [String]()
    var closes = 0
    var hold = false
    var pending: ((Bool) -> Void)?

    init(_ source: LiveAudioSource, immediate: Bool) {
        self.source = source
        self.immediate = immediate
    }

    func connect(query: [URLQueryItem], event: @escaping @MainActor (DeepgramSocketEvent) -> Void) {
        for item in query { self.query[item.name] = item.value }
        emit = event
        if immediate { emit(.opened) }
    }

    func send(_ message: URLSessionWebSocketTask.Message, completion: @escaping @MainActor (Bool) -> Void) {
        precondition(pending == nil && closes == 0)
        pending = { [self] accepted in
            pending = nil
            if accepted {
                switch message {
                case .data(let data): binary.append(data)
                case .string(let text): controls.append(text)
                @unknown default: fatalError()
                }
            }
            completion(accepted)
        }
        if !hold { pending?(true) }
    }

    func close() { closes += 1 }

    func text(_ text: String) { emit(.message(Data(text.utf8))) }

    func result(_ words: String, final: Bool = true, start: Double = 0) {
        text("""
        {"type":"Results","channel_index":[0,1],"start":\(start),"is_final":\(final),"speech_final":\(final),
         "channel":{"alternatives":[{"transcript":"\(words)"}]}}
        """)
    }
}

@MainActor
private final class Meeting {
    var time = Date(timeIntervalSinceReferenceDate: 100)
    var sockets = [Socket]()
    var events = [DeepgramTranscriptEvent]()
    var failures = [LiveTranscriptionFailure]()
    var openFirst = true
    let id = UUID()
    lazy var session = LiveTranscriptionSession(
        id: id, language: "de", now: { [unowned self] in time },
        makeSocket: { [unowned self] source in
            let socket = Socket(source, immediate: openFirst && sockets.isEmpty)
            sockets.append(socket)
            return socket
        },
        onEvent: { [unowned self] in events.append($0) },
        onFailure: { [unowned self] in failures.append($0) }
    )
    lazy var system = session.input(.system, enabled: true)!
    lazy var mic = session.input(.microphone, enabled: true)!

    func start(_ source: LiveAudioSource = .system) async {
        try! await session.start(primary: source)
    }

    func advance(_ seconds: Double) {
        time.addTimeInterval(seconds)
        session.tick(.system)
        session.tick(.microphone)
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func stop() async {
        session.beginStop()
        for socket in sockets where socket.closes == 0 { socket.emit(.closed(1000)) }
        await session.stop()
        precondition(sockets.allSatisfy { $0.closes == 1 })
    }
}

@MainActor
enum LiveStreamTests {
    static func run() async {
        gate()
        await isolation()
        await pauses()
        await disableAndFinalize()
        await recovery()
        await limits()
        await comparison()
        print("Live audio gate, mono sockets, timing, finalization, retries and meeting deadlines passed.")
    }

    private static func gate() {
        var gate = LiveAudioGate()
        precondition(gate.process(pcm(38, 5000)).isEmpty)
        let burst = pcm(0, 1600) + pcm(-39, 160) + pcm(0, 2000)
        precondition(gate.process(burst) == [pcm(38, 3200), burst])
        for _ in 0..<13 { precondition(gate.process(pcm(0, 1024)).count == 1) }
        precondition(gate.process(pcm(1, 3201)).isEmpty)
        precondition(gate.process(pcm(2, 160)).isEmpty)
        let partial = pcm(0, 160) + pcm(39, 17)
        precondition(gate.process(partial) == [pcm(1, 3040) + pcm(2, 160), partial])
    }

    private static func isolation() async {
        let m = Meeting()
        await m.start()
        let remote = m.sockets[0]
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let silent = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        silent.frameLength = 4096
        for channel in 0..<2 { silent.floatChannelData![channel].update(repeating: 0, count: 4096) }
        let encoder = AudioChunkEncoder()
        for _ in 0..<100 {
            let block = try! encoder.encode(pcmBuffer: silent)
            m.system(block)
            m.mic(block)
        }
        await m.drain()
        precondition(m.sockets.count == 1 && remote.binary.isEmpty && remote.controls.isEmpty)
        for _ in 0..<9 { m.advance(1) }
        precondition(remote.controls == [keepAlive, keepAlive, keepAlive])
        for _ in 0..<20 { m.system(pcm(500)); m.mic(pcm(16)) }
        await m.drain()
        precondition(m.sockets.count == 1 && remote.binary == [pcm(0, 3200)] + Array(repeating: pcm(500), count: 20))
        m.mic(pcm(-327))
        m.system(pcm(111))
        m.mic(pcm(-500))
        await m.drain()
        let mic = m.sockets[1]
        precondition(mic.binary.isEmpty && remote.binary.last == pcm(111))
        precondition(m.sockets.map(\.source) == [.system, .microphone])
        for socket in m.sockets {
            let q = socket.query
            precondition(q["language"] == "de" && q["speechara_session_id"] == m.id.uuidString)
            precondition(q["channels"] == "1" && q["multichannel"] == nil && q["model"] == "nova-3")
            precondition(q["endpointing"] == "500" && q["diarize"] == "false" && q["interim_results"] == "true")
            precondition(q["sample_rate"] == "16000" && q["encoding"] == "linear16")
        }
        let captured = m.time
        m.advance(2)
        mic.emit(.opened)
        precondition(mic.binary == [pcm(16, 3200), pcm(-327), pcm(-500)])
        mic.result("same", final: false)
        remote.result("same")
        mic.result("same")
        mic.result("same")
        let nonempty = m.events.map(\.result).filter { !$0.transcript.isEmpty }
        precondition(nonempty.map(\.source) == [.microphone, .system, .microphone])
        precondition(nonempty.first?.start == captured.addingTimeInterval(-0.3))
        for _ in 0..<50 { m.system(pcm(500)); m.mic(pcm(0)) }
        await m.drain()
        precondition(mic.binary.count == 11 && remote.binary.count == 72)
        m.advance(2)
        m.system(pcm(500))
        await m.drain()
        m.advance(1)
        precondition(mic.controls == [keepAlive] && remote.controls.last != keepAlive)
        await m.stop()
    }

    private static func pauses() async {
        let m = Meeting()
        await m.start(.microphone)
        let socket = m.sockets[0]
        m.mic(pcm(70))
        for _ in 0..<4 { m.mic(pcm(0)) }
        m.mic(pcm(100))
        for _ in 0..<50 { m.mic(pcm(0)) }
        await m.drain()
        precondition(socket.binary.count == 14 && socket.source == .microphone)
        m.advance(5)
        precondition(socket.controls == [keepAlive])
        m.mic(pcm(500))
        await m.drain()
        precondition(m.sockets.count == 1 && Array(socket.binary.suffix(2)) == [pcm(0, 3200), pcm(500)])
        socket.result("resume", start: 1.4)
        precondition(m.events.last?.result.start == m.time.addingTimeInterval(-0.3))
        await m.stop()
    }

    private static func disableAndFinalize() async {
        let m = Meeting()
        await m.start()
        let test = m.session.input(.microphone, enabled: false)
        precondition(test == nil && m.sockets.count == 1)
        m.mic(pcm(10))
        m.mic(pcm(100))
        await m.drain()
        let stale = m.sockets[1]
        let old = m.mic
        _ = m.session.input(.microphone, enabled: false)
        m.mic = m.session.input(.microphone, enabled: true)!
        old(pcm(321))
        stale.emit(.opened)
        m.mic(pcm(456))
        await m.drain()
        let mic = m.sockets[2]
        mic.emit(.opened)
        precondition(stale.binary.isEmpty && mic.binary == [pcm(456)])
        mic.result("draft", final: false)
        m.advance(1)
        precondition(mic.controls == [finalize])
        mic.result("complete")
        precondition(m.events.last?.result.transcript == "complete")
        m.advance(3)
        precondition(mic.controls == [finalize, keepAlive])
        mic.hold = true
        m.mic(pcm(567))
        m.mic(pcm(678))
        await m.drain()
        _ = m.session.input(.microphone, enabled: false)
        mic.hold = false
        mic.pending?(true)
        precondition(mic.binary == [pcm(456), pcm(567)] && mic.controls.last == finalize)
        m.advance(2)
        precondition(m.events.last?.result.speechFinal == true && m.events.last?.result.transcript == "")
        m.session.beginStop()
        mic.result("late final", start: 2)
        await m.stop()
        mic.result("ignored")
        precondition(m.events.last?.result.transcript == "late final")
    }

    private static func recovery() async {
        let m = Meeting()
        await m.start()
        m.mic(pcm(100))
        await m.drain()
        let first = m.sockets[1]
        first.emit(.closed(1006))
        m.mic(pcm(200))
        m.system(pcm(300))
        await m.drain()
        let second = m.sockets[2]
        second.emit(.opened)
        first.result("stale")
        precondition(m.events.isEmpty && second.binary == [pcm(100), pcm(200)])
        precondition(second.query == first.query && m.sockets[0].binary == [pcm(300)])
        second.emit(.closed(1006))
        precondition(m.failures.count == 1 && m.sockets.count == 3)
        await m.stop()

        for accepted in [false, true] {
            let m = Meeting()
            await m.start()
            let socket = m.sockets[0]
            m.system(pcm(100))
            await m.drain()
            socket.hold = true
            m.system(pcm(200))
            m.system(pcm(300))
            await m.drain()
            socket.emit(.closed(1006))
            precondition(m.sockets.count == 1)
            socket.pending?(accepted)
            let next = m.sockets[1]
            next.emit(.opened)
            precondition(socket.binary + next.binary == [pcm(100), pcm(200), pcm(300)])
            await m.stop()
        }

        let rejected = Meeting()
        await rejected.start()
        let sender = rejected.sockets[0]
        rejected.system(pcm(123))
        await rejected.drain()
        sender.hold = true
        rejected.system(pcm(234))
        await rejected.drain()
        sender.pending?(false)
        let retry = rejected.sockets[1]
        retry.emit(.opened)
        precondition(sender.binary == [pcm(123)] && retry.binary == [pcm(234)])
        retry.hold = true
        rejected.system(pcm(345))
        await rejected.drain()
        rejected.advance(8)
        guard case .timeout = rejected.failures.first else { fatalError() }
        await rejected.stop()
        retry.pending?(false)
        precondition(rejected.sockets.count == 2)

        let timeout = Meeting()
        timeout.openFirst = false
        let startup = Task { try await timeout.session.start(primary: .system) }
        await timeout.drain()
        timeout.advance(8)
        timeout.advance(8)
        do {
            try await startup.value
            fatalError("Startup should have failed")
        } catch LiveTranscriptionFailure.timeout {} catch { fatalError() }
        precondition(timeout.sockets.count == 2)
        await timeout.stop()

        let stop = Meeting()
        await stop.start()
        stop.mic(pcm(100))
        await stop.drain()
        stop.advance(8)
        await stop.stop()
        stop.sockets[2].emit(.opened)
        stop.mic(pcm(300))
        await stop.drain()
        stop.advance(30)
        precondition(stop.sockets.count == 3 && stop.sockets[2].binary.isEmpty && stop.failures.isEmpty)

        let full = Meeting()
        await full.start()
        full.mic(pcm(100, 256000))
        await full.drain()
        precondition(full.failures.isEmpty)
        full.mic(pcm(100, 1))
        await full.drain()
        guard case .overflow = full.failures.first else { fatalError() }
        await full.stop()
    }

    private static func limits() async {
        for code in [4408, 4409] {
            for closeFirst in [true, false] {
                let m = Meeting()
                await m.start()
                let socket = m.sockets[0]
                if closeFirst { socket.emit(.closed(code)) }
                socket.text(#"{"type":"SpeecharaSessionEnded","code":\#(code)}"#)
                socket.emit(.closed(code))
                m.advance(500)
                guard case .limit(let actual) = m.failures.first else { fatalError() }
                precondition(actual == code && m.failures.count == 1 && m.sockets.count == 1)
                await m.stop()
            }
        }
        let m = Meeting()
        await m.start()
        m.mic(pcm(100))
        await m.drain()
        let mic = m.sockets[1]
        mic.emit(.opened)
        m.advance(170)
        m.sockets[0].result("remote", final: false)
        m.advance(170)
        precondition(m.failures.isEmpty)
        mic.result("local")
        precondition(m.events.last?.result.source == .microphone)
        m.advance(179)
        mic.result("   ")
        m.sockets[0].text(#"{"type":"Metadata"}"#)
        m.system(pcm(999))
        await m.drain()
        m.advance(1)
        mic.emit(.closed(4409))
        guard case .limit(4409) = m.failures.first else { fatalError() }
        precondition(m.failures.count == 1)
        await m.stop()

        let long = Meeting()
        await long.start()
        for _ in 0..<89 {
            long.advance(100)
            long.sockets[0].result("active", final: false)
        }
        long.advance(100)
        guard case .limit(4408) = long.failures.first else { fatalError() }
        precondition(long.id != m.id)
        await long.stop()
    }

    private static func comparison() async {
        let m = Meeting()
        await m.start()
        let mixer = MixedAudioStreamMixer()
        let counter = RecordingCounter()
        let recorder = LocalAudioRecordingService()
        try! await recorder.startRecording(isEnabled: true)
        await mixer.setOutputHandler { chunk in
            await recorder.appendMixedAudio(chunk.recordingPCM)
            await counter.add(chunk)
        }
        await mixer.setSystemEnabled(true)
        await mixer.setMicrophoneEnabled(true)
        for i in 0..<250 {
            let remote = pcm((100..<150).contains(i) ? 500 : 0, 1024)
            let local = pcm((125..<175).contains(i) ? 500 : 0, 1024)
            m.time.addTimeInterval(0.064)
            m.system(remote)
            m.mic(local)
            await mixer.appendSystemAudio(remote)
            await mixer.appendMicrophoneAudio(local)
            await mixer.drainRemainingAudio()
            await m.drain()
            if i == 99 { precondition(m.sockets.count == 1 && m.sockets[0].binary.isEmpty) }
            if i == 125 { m.sockets[1].emit(.opened) }
        }
        let bytes = m.sockets.map { $0.binary.reduce(0) { $0 + $1.count } }
        let sizes = await counter.sizes
        let url = try! await recorder.finishRecording()!
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try! AVAudioFile(forReading: url)
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        precondition(abs(seconds - 16) < 0.1, "Recorded duration: \(seconds)")
        precondition(bytes == [135424, 135424] && sizes == (1024000, 512000))
        print("M4A duration: \(seconds) s")
        print("16 s fixture: stereo \(sizes.0), mono STT \(bytes), recording \(sizes.1) bytes")
        await m.stop()
    }
}

private actor RecordingCounter {
    var sizes = (0, 0)
    func add(_ output: MixedAudioStreamMixer.Output) {
        sizes.0 += output.transcriptionPCM.count
        sizes.1 += output.recordingPCM.count
    }
}
