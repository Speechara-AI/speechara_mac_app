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
    var route = SpeechRoute.standard
    var captions = [LiveAudioSource]()
    var switches = [Int?]()
    var available = 120
    var pauseBalance = false
    var balanceReply: CheckedContinuation<Int, Never>?
    let id = UUID()
    lazy var session = LiveTranscriptionSession(
        id: id, language: "de", now: { [unowned self] in time },
        makeSocket: { [unowned self] source in
            let socket = Socket(source, immediate: openFirst && sockets.isEmpty)
            sockets.append(socket)
            return socket
        },
        route: route, balance: { [unowned self] in
            if pauseBalance { return await withCheckedContinuation { balanceReply = $0 } }
            if available < 0 { throw LiveTranscriptionFailure.balanceUnavailable }
            return available
        },
        onSwitch: { [unowned self] in switches.append($0) },
        onCaption: { [unowned self] source, value in
            precondition(value.translated == "Привет")
            captions.append(source)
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
        try! providerContract()
        await providerStreams()
        gate()
        await isolation()
        await silentMicrophone()
        await microphoneVoiceRequired()
        await pauses()
        await disableAndFinalize()
        await recovery()
        await sustainedInput(.system)
        await sustainedInput(.microphone)
        await batchRecovery()
        await limits()
        await comparison()
        print("Live audio gate, mono sockets, timing, finalization, retries and meeting deadlines passed.")
    }

    private static func providerContract() throws {
        let url = URL(string: "https://example.invalid/api/settings/speech-provider")!
        let read = try SpeechSettingsAction.read.request(endpoint: url)
        precondition(read.httpMethod == "GET" && read.httpBody == nil)
        let save = try SpeechSettingsAction.save(7, .qwen, " sample-only ", "cn-beijing", "work-1").request(endpoint: url)
        let body = try JSONSerialization.jsonObject(with: save.httpBody!) as! [String: Any]
        precondition(save.httpMethod == "PUT" && save.url == url && save.timeoutInterval == 26)
        precondition(body["workspace"] as? String == "work-1" && body["secret"] as? String == "sample-only")
        let toggle = try SpeechSettingsAction.toggle(7, false).request(endpoint: url)
        precondition(toggle.httpMethod == "PATCH" && !String(decoding: toggle.httpBody!, as: UTF8.self).contains("secret"))
        let delete = try SpeechSettingsAction.delete(8).request(endpoint: url)
        precondition(delete.httpMethod == "DELETE" && delete.url?.query == "revision=8" && delete.httpBody == nil)
        for code in [409, 422, 503] {
            do { _ = try SpeechSettingsAction.decode(Data(), status: code); fatalError() }
            catch SpeechSettingsError.changed { precondition(code == 409) }
            catch SpeechSettingsError.invalid { precondition(code == 422) }
            catch SpeechSettingsError.unavailable { precondition(code == 503) }
        }
        let data = Data(#"{"provider":null,"region":"","workspace":"","enabled":false,"revision":0,"configured":true,"openAiEnabled":false}"#.utf8)
        let standard = try SpeechSettingsAction.decode(data, status: 200).route(target: "off")
        precondition(standard == .standard)
        for provider in SpeechProvider.allCases {
            let status = SpeechProviderStatus(provider: provider, region: "", workspace: "", enabled: true,
                                              revision: 7, configured: true, openAiEnabled: provider != .openai)
            let route = try? status.route(target: "ru")
            precondition((route == nil) == (provider == .openai))
            precondition(((try? status.route(target: "off")) != nil) == (provider == .soniox))
        }
        print("PASS personal speech settings, secret isolation, revision conflict, provider and target constraints")
    }

    private static func providerStreams() async {
        let m = Meeting()
        m.route = .personal(.soniox, 12, "ru")
        let start = Task { try await m.session.start(primary: .system) }
        await m.drain()
        let own = m.sockets[0]
        precondition(own.query["revision"] == "12" && own.query["target"] == "ru" && own.query["language"] == "de")
        precondition(own.query.count == 4 && own.query["speechara_session_id"] == m.id.uuidString)
        m.system(pcm(500))
        await m.drain()
        precondition(own.binary.isEmpty)
        let ready = #"{"ready":true}"#
        let delta = #"{"original":"Hi","translated":"Привет","interim":"","interimTranslation":""}"#
        own.text(ready)
        try! await start.value
        precondition(own.binary.count == 1)
        own.text(delta)
        let mic = m.session.microphoneInput(enabled: true)!
        mic(pcm(500), false, m.time)
        await m.drain()
        precondition(m.sockets.count == 1)
        mic(pcm(150), true, m.time)
        await m.drain()
        let local = m.sockets[1]
        local.emit(.opened)
        precondition(local.binary.isEmpty)
        local.text(ready)
        local.text(delta)
        precondition(m.captions == [.system, .microphone] && m.events.isEmpty)
        _ = m.session.microphoneInput(enabled: false)
        local.text(delta)
        precondition(m.captions.count == 2)
        own.emit(.closed(1006))
        let retry = m.sockets[2]
        precondition(m.switches.isEmpty && retry.query == own.query)
        retry.emit(.closed(1006))
        await m.drain()
        precondition(m.switches == [nil] && m.sockets.count == 4)
        let plan = m.sockets[3]
        plan.emit(.opened)
        precondition(plan.query["speechara_ack"] == "1" && plan.query["speechara_session_id"] == m.id.uuidString)
        precondition(plan.query["revision"] == nil && plan.binary.isEmpty && m.switches.count == 1)
        own.text(delta)
        m.system(pcm(500))
        plan.text(ready)
        await m.drain()
        precondition(m.switches == [nil, 120] && plan.binary.isEmpty && m.captions.count == 2)
        m.session.input(.system, enabled: true)!(pcm(650))
        await m.drain()
        precondition(plan.binary == [pcm(650)])
        await m.stop()

        for code in [4410, 4408, 4409, 4411] {
            let f = Meeting()
            f.route = .personal(.gemini, 7, "fr")
            f.available = 0
            let starting = Task { try await f.session.start(primary: .system) }
            await f.drain()
            f.sockets[0].emit(.closed(code))
            do { try await starting.value; fatalError("unexpected paid fallback") }
            catch LiveTranscriptionFailure.providerChanged { precondition(code == 4410) }
            catch LiveTranscriptionFailure.limit(let actual) { precondition(actual == code) }
            catch LiveTranscriptionFailure.noMinutes { precondition(code == 4411) }
            catch { fatalError("unexpected failure") }
            precondition(f.sockets.count == 1 && f.switches.count == (code == 4411 ? 1 : 0))
            await f.stop()
        }
        let timed = Meeting()
        timed.route = .personal(.soniox, 1, "off")
        let waiting = Task { try await timed.session.start(primary: .system) }
        await timed.drain()
        timed.sockets[0].emit(.closed(4411))
        await timed.drain()
        timed.advance(25)
        timed.advance(25)
        do { try await waiting.value; fatalError() } catch {}
        precondition(timed.switches == [nil] && timed.sockets.count == 3)
        await timed.stop()
        for delay in [false, true] {
            let f = Meeting()
            f.route = .personal(.soniox, 10, "off")
            f.pauseBalance = delay
            f.available = -1
            let task = Task { try await f.session.start(primary: .system) }
            await f.drain()
            f.sockets[0].text(ready)
            try! await task.value
            f.sockets[0].emit(.closed(4411))
            await f.drain()
            if delay {
                precondition(f.balanceReply != nil)
                await f.stop()
                f.balanceReply?.resume(returning: 220)
                await f.drain()
                precondition(f.failures.isEmpty)
            } else {
                guard case .balanceUnavailable = f.failures.first else { fatalError() }
                await f.stop()
            }
            precondition(f.switches == [nil] && f.sockets.count == 1)
        }

        let cancelled = Meeting()
        cancelled.route = .personal(.qwen, 3, "ru")
        let pending = Task { try await cancelled.session.start(primary: .system) }
        await cancelled.drain()
        cancelled.sockets[0].emit(.closed(4411))
        await cancelled.drain()
        let fallback = cancelled.sockets[1]
        fallback.emit(.opened)
        await cancelled.stop()
        fallback.text(ready)
        do { try await pending.value; fatalError() } catch is CancellationError {} catch { fatalError() }
        precondition(cancelled.switches == [nil] && fallback.binary.isEmpty)
        let fresh = Meeting()
        fresh.route = .personal(.qwen, 4, "ru")
        let restarted = Task { try await fresh.session.start(primary: .system) }
        await fresh.drain()
        fresh.sockets[0].text(ready)
        try! await restarted.value
        precondition(fresh.switches.isEmpty && fresh.sockets[0].query["revision"] == "4")
        precondition(fresh.sockets[0].query["speechara_ack"] == nil && fresh.id != cancelled.id)
        await fresh.stop()
        print("PASS unknown balance, cancellation during balance and handshake, late ready, new personal session")
        print("PASS two personal sockets, ack, mic mute, retry, no replay, limits, balance and fallback timeout")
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

    private static func microphoneVoiceRequired() async {
        let m = Meeting()
        await m.start()
        let input = m.session.microphoneInput(enabled: true)!
        let system = m.sockets[0]
        // External input measured about -48 dBFS while the listener was silent.
        var seed: UInt32 = 42
        let noise = (0..<1600).map { _ -> Int16 in
            seed = 1664525 &* seed &+ 1013904223
            return Int16(seed % 451) - 225
        }.withUnsafeBytes { Data($0) }
        var old = LiveAudioGate()
        precondition(!old.process(noise).isEmpty)
        let quiet = (0..<1600).map { i -> Int16 in
            let phase = Double.pi * Double(i) / 40
            return Int16(24 * sin(phase) + 12 * sin(4 * phase) + 8 * sin(9 * phase))
        }.withUnsafeBytes { Data($0) }
        for _ in 0..<100 {
            input(noise, false, m.time)
            m.system(pcm(300))
        }
        await m.drain()
        precondition(m.sockets.count == 1 && system.binary.count == 100)
        system.result("remote only")
        precondition(m.events.map(\.result.source) == [.system])
        input(quiet, true, m.time)
        await m.drain()
        let mic = m.sockets[1]
        mic.emit(.opened)
        precondition(mic.binary == [noise + noise, quiet])
        for _ in 0..<20 { input(noise, false, m.time) }
        await m.drain()
        precondition(mic.binary.count == 10)
        func result(_ word: String, _ start: Double, _ duration: Double) {
            mic.text("""
            {"type":"Results","start":\(start),"duration":\(duration),"is_final":true,"speech_final":true,
             "channel":{"alternatives":[{"transcript":"\(word)"}]}}
            """)
        }
        result("pre-roll noise", 0.0, 0.15)
        result("quiet answer", 0.19, 0.2)
        result("tail noise", 0.5, 0.1)
        let local = m.events.map(\.result).filter { $0.source == .microphone && !$0.transcript.isEmpty }
        precondition(local.map(\.transcript) == ["quiet answer"])
        _ = m.session.microphoneInput(enabled: false)
        let resumed = m.session.microphoneInput(enabled: true)!
        input(quiet, true, m.time)
        resumed(noise, false, m.time)
        await m.drain()
        precondition(mic.binary.count == 10)
        resumed(quiet, true, m.time)
        await m.drain()
        precondition(mic.binary.suffix(2) == [noise, quiet])
        result("stale reply", 0.2, 0.1)
        result("new answer", 1.2, 0.1)
        let spoken = m.events.map(\.result).filter { $0.source == .microphone && !$0.transcript.isEmpty }
        precondition(spoken.map(\.transcript) == ["quiet answer", "new answer"])
        await m.stop()
        print("PASS no microphone stream for -48 dBFS background, confirmed quiet voice, tail and re-enable")
    }

    private static func silentMicrophone() async {
        let m = Meeting()
        await m.start()
        let remote = m.sockets[0]
        for _ in 0..<30 {
            m.time.addTimeInterval(0.1)
            m.system(pcm(300))
            m.mic(pcm(0))
            await m.drain()
        }
        let start = m.time.addingTimeInterval(-3)
        remote.text("""
        {"type":"Results","start":0,"duration":3,"is_final":true,"speech_final":true,
         "channel":{"alternatives":[{"transcript":"Can you hear me?",
         "words":[{"start":0.25,"end":0.6},{"start":2.2,"end":2.5}]}]}}
        """)
        precondition(m.sockets.count == 1 && m.events.count == 1 && m.events[0].result.source == .system)
        let range = m.events[0].result.speechRange!
        precondition(abs(range.lowerBound.timeIntervalSince(start) - 0.25) < 0.001)
        precondition(abs(range.upperBound.timeIntervalSince(start) - 2.5) < 0.001)
        remote.text("""
        {"type":"Results","start":1,"duration":1,"is_final":true,"speech_final":true,
         "channel":{"alternatives":[{"transcript":"Again"}]}}
        """)
        let fallback = m.events.last!.result.speechRange!
        precondition(abs(fallback.upperBound.timeIntervalSince(fallback.lowerBound) - 1) < 0.001)
        precondition(m.failures.isEmpty)
        await m.stop()
        print("PASS silent mic, system-only socket, speech timestamps and duration fallback")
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

    // A 512-frame tap at 48 kHz produces 170/171 mono samples about every 10.7 ms.
    // Model a send callback every 18.67 ms, never a timeout. The old sender filled
    // its 16-second queue after ~37 seconds with ~686 kB handed to the transport.
    private static func sustainedInput(_ source: LiveAudioSource) async {
        let m = Meeting()
        await m.start(source)
        let send = source == .system ? m.system : m.mic
        let socket = m.sockets[0]
        socket.hold = true
        var expected = Data()
        var nextCompletion = 7
        var maxBacklog = 0
        var accepted = 0
        let started = m.time
        // One simulated tick is 128 samples at 48 kHz. No real sleeps or network.
        for i in 0..<4_000 {
            let tick = i * 4
            if tick >= nextCompletion {
                m.time = started.addingTimeInterval(Double(nextCompletion) / 375)
                precondition(socket.pending != nil)
                socket.pending?(true)
                accepted += socket.binary.last!.count
                nextCompletion += 7
            }
            m.time = started.addingTimeInterval(Double(tick) / 375)
            let data = pcm(Int16(100 + i), (i + 1) * 512 / 3 - i * 512 / 3)
            expected.append(data)
            send(data)
            await m.drain()
            maxBacklog = max(maxBacklog, expected.count - accepted)
            if i % 94 == 0 { m.session.tick(source) }
            if let failure = m.failures.first {
                fatalError("At block \(i), sent \(accepted) bytes, outstanding \(expected.count - accepted): \(failure.localizedDescription)")
            }
        }
        socket.hold = false
        socket.pending?(true)
        precondition(socket.binary.reduce(into: Data()) { $0.append($1) } == expected)
        precondition(maxBacklog < 3_200 && m.sockets.count == 1 && socket.controls.isEmpty)
        socket.result("still live")
        precondition(m.events.last?.result.transcript == "still live")
        print("PASS \(source): \(expected.count) bytes intact, max backlog \(maxBacklog), \(socket.binary.count) sends")
        await m.stop()
    }

    private static func batchRecovery() async {
        let a = pcm(101, 160), b = pcm(102, 160), c = pcm(103, 160), d = pcm(104, 160)
        for accepted in [false, true] {
            let m = Meeting()
            await m.start()
            let old = m.sockets[0]
            old.hold = true
            m.system(a)
            m.system(b)
            await m.drain()
            precondition(old.pending != nil) // first packet did not wait for a batch
            m.time.addTimeInterval(0.5)
            m.system(c)
            await m.drain()
            old.pending?(true) // b+c now in flight, with distinct capture times
            m.system(d)
            await m.drain()
            old.emit(.closed(1006))
            precondition(m.sockets.count == 1)
            old.pending?(accepted)
            let next = m.sockets[1]
            next.emit(.opened)
            precondition(old.binary == (accepted ? [a, b + c] : [a]))
            precondition(next.binary == (accepted ? [d] : [b + c + d]))
            precondition(next.query == old.query && m.failures.isEmpty)
            if !accepted {
                next.result("after gap", start: 0.01)
                precondition(m.events.last?.result.start == m.time.addingTimeInterval(-0.01))
            }
            await m.stop()
        }

        let m = Meeting()
        await m.start()
        let system = m.sockets[0]
        for _ in 0..<150 { m.mic(a) }
        m.system(d)
        await m.drain()
        let mic = m.sockets[1]
        precondition(system.binary == [d] && mic.binary.isEmpty)
        mic.emit(.opened)
        precondition(mic.binary.first?.count == 6_400 && mic.binary.last?.count == 3_200)
        precondition(mic.binary.reduce(into: Data()) { $0.append($1) } == pcm(101, 160 * 150))
        mic.hold = true
        m.mic(a)
        m.mic(b)
        m.mic(c)
        await m.drain()
        mic.pending?(true)
        m.mic(d)
        await m.drain()
        _ = m.session.input(.microphone, enabled: false)
        m.mic = m.session.input(.microphone, enabled: true)!
        m.mic(a)
        await m.drain()
        mic.hold = false
        mic.pending?(true)
        precondition(mic.binary.suffix(3) == [a, b + c, a] && mic.controls == [finalize])
        precondition(m.failures.isEmpty && m.sockets.count == 2)
        await m.stop()
        print("PASS batch acceptance/rejection, gap timing, independent catch-up, disable and restart")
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
