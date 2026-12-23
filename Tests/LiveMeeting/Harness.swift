
// Appended to SubtitleViewModel.swift by test_live_meeting.sh to exercise
// private event handlers without starting capture, authentication or a call.
extension SubtitleViewModel {
    // Transcribed twice with an open mic and a silent listener.
    // No meeting audio or account data is used. The two sockets can finish in either order.
    private static func checkEcho() {
        let suite = "ai.speechara.echo.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSinceReferenceDate: 900)
        for micFirst in [false, true] {
            let model = SubtitleViewModel(defaults: defaults)
            model.clearSubtitles()
            defer { model.meetingHistoryAutosaveTask?.cancel() }
            func event(_ source: LiveAudioSource, _ text: String, _ seconds: Double, draft: Bool = false) {
                let result = DeepgramTranscriptResult(transcript: text, speechFinal: !draft,
                    source: source, start: start.addingTimeInterval(seconds))
                model.applyDeepgramEvent(draft ? .interim(result) : .final(result))
            }
            let system = "For now, it's this condition part."
            let local = "The... For now, it's this condition part."
            var lateID: UUID?
            if micFirst {
                event(.microphone, local, 0.1)
                lateID = model.transcriptEntries.first!.id
                model.applyTranslationEvent(.completed(lateID!, "Повтор"))
            }
            event(.system, system, 0)
            if !micFirst { event(.microphone, local, 0.1) }
            if let lateID { model.applyTranslationEvent(.completed(lateID, "Опоздавший перевод")) }
            precondition(model.transcriptEntries.map(\.source) == [.system], "echo was labelled Me")
            precondition(model.translationEntries.isEmpty && model.meetingHistoryTranscriptBlocks().count == 1)
            precondition(model.transcriptForAnswerAssist() == "[REMOTE] " + system)
            event(.system, "Which is evaluated, like, the most... The time for it.", 2)
            event(.microphone, "Which is evaluated, like the most", 2.2)
            event(.microphone, "the time for it. And, I would like to", 2.6, draft: true)
            event(.system, "And, yeah, I would like to", 3, draft: true)
            precondition(model.liveTranscriptEntries.map(\.source) == [.system])
            event(.microphone, "the time for it. And, I would like to", 2.6)
            event(.system, "And, yeah, I would like to", 3)
            precondition(model.transcriptEntries.map(\.source) == [.system, .system, .system])
            event(.system, "Yes", 5)
            event(.microphone, "Yes", 5.05)
            event(.microphone, "For now, it's this condition part.", 8)
            event(.system, "Let us make the change", 10)
            event(.microphone, "Let us make the change tomorrow", 10.1)
            event(.system, "Please check the second column.", 12, draft: true)
            event(.microphone, "Please check the second column.", 12.1, draft: true)
            precondition(model.liveTranscriptEntries.map(\.source) == [.system])
            event(.system, "Please check the third column.", 12)
            event(.microphone, "Please check the second column.", 12.1)
            let mine = model.transcriptEntries.filter { $0.source == .microphone }
            precondition(mine.map(\.text) == ["Yes", system, "Let us make the change tomorrow", "Please check the second column."])
            event(.system, "We should not approve this change.", 14)
            event(.microphone, "We should approve this change.", 14.1)
            event(.microphone, "No... We should not approve this change.", 14.2)
            precondition(model.transcriptEntries.suffix(2).allSatisfy { $0.isMicrophone })
            let phrase = "This is the last question"
            let at = start.addingTimeInterval(18)
            func timed(_ source: LiveAudioSource, from: Double, to: Double) {
                let range = at.addingTimeInterval(from)...at.addingTimeInterval(to)
                model.applyDeepgramEvent(.final(.init(transcript: phrase, speechFinal: true,
                    source: source, start: range.lowerBound, speechRange: range)))
            }
            timed(.system, from: 0, to: 2.5)
            timed(.microphone, from: 1, to: 2.7)
            precondition(model.transcriptEntries.last?.source == .system)
            timed(.microphone, from: 2.6, to: 3.1)
            precondition(model.transcriptEntries.last?.source == .microphone)
            model.streamingSessionGeneration = UUID()
            timed(.microphone, from: 0, to: 2.5)
            precondition(model.transcriptEntries.filter { $0.isMicrophone && $0.text == phrase }.count == 2)
            print("PASS echo, split phrases, mixed speech, late translation, corrections, repeats. Mic first: \(micFirst)")
        }
    }

    private static func checkPersonalProvider() {
        let suite = "ai.speechara.personal.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SubtitleViewModel(defaults: defaults)
        defer { model.meetingHistoryAutosaveTask?.cancel() }
        model.clearSubtitles()
        model.isTranslationEnabled = true
        model.personalProvider = .soniox
        model.isSystemAudioListening = true
        model.markBillingUsageStartedIfNeeded()
        precondition(model.billingUsageIntervalStartedAt == nil && model.makeBillingUsageEventIfNeeded() == nil)
        let time = Date(timeIntervalSinceReferenceDate: 600)
        func send(_ source: LiveAudioSource, _ original: String, _ translated: String, _ seconds: Double,
                  _ preview: String = "", _ previewTranslation: String = "") {
            model.applyProviderCaption(.init(original: original, translated: translated, interim: preview,
                interimTranslation: previewTranslation), source: source, at: time.addingTimeInterval(seconds))
        }
        send(.system, "", "", 0, "Hell", "При")
        precondition(model.liveSubtitlePreview == "Hell" && model.liveTranslationPreview == "При")
        send(.system, "Hello", "", 0.1)
        send(.microphone, "Yes", "Да", 0.2)
        send(.system, " there", "Привет", 0.3)
        precondition(model.transcriptEntries.map(\.text) == ["Hello there", "Yes"])
        precondition(model.translationEntries.map(\.text) == ["Привет", "Да"])
        precondition(model.translationEntries.map(\.source) == [.system, .microphone])
        precondition(model.liveSubtitlePreview.isEmpty && model.liveTranslationPreview.isEmpty)
        send(.microphone, "This is a test sentence", "Повтор", 5)
        send(.system, "This is a test sentence", "Проверка", 5.15)
        send(.microphone, "", " ещё", 5.2)
        precondition(model.transcriptEntries.count == 3 && model.translationEntries.count == 3)
        precondition(model.meetingHistoryTranscriptBlocks().count == 3)
        send(.microphone, " with my reply", "", 5.5)
        precondition(model.transcriptEntries.contains { $0.text == "This is a test sentence with my reply" })
        let generation = model.streamingSessionGeneration
        model.switchToSpeechara(remaining: nil, generation: generation)
        model.markBillingUsageStartedIfNeeded()
        precondition(model.billingUsageIntervalStartedAt == nil)
        model.switchToSpeechara(remaining: 120, generation: generation)
        model.markBillingUsageStartedIfNeeded()
        let started = model.billingUsageIntervalStartedAt!
        model.meetingHistoryEndedAt = started.addingTimeInterval(5)
        let usage = model.makeBillingUsageEventIfNeeded()!
        precondition(usage.clientSessionId == "byok:" + generation.uuidString.lowercased())
        precondition(usage.durationSeconds == 5 && model.makeBillingUsageEventIfNeeded() == nil)
        model.resetSpeechRoute()
        precondition(model.speechProviderNotice == nil && model.fallbackSessionID == nil)
        print("PASS personal captions, overlapping replies, history, no personal usage, one paid fallback interval")
    }

    private static func checkProviderDubbing() {
        let suite = "ai.speechara.providerVoice.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SubtitleViewModel(defaults: defaults)
        defer { model.meetingHistoryAutosaveTask?.cancel() }
        model.personalProvider = .qwen
        model.isTranslationEnabled = true
        precondition(!model.isVoiceEnabled)
        let output = TestDubbingOutput()
        func start() {
            model.isVoiceEnabled = true
            let voice = SpokenTranslation(output: output)
            model.voice = voice
            voice.prepare(language: "ru")
            voice.start(excludesOwnAudio: true)
        }
        func send(_ text: String, source: LiveAudioSource = .system, preview: String = "") {
            model.applyProviderCaption(.init(original: "", translated: text, interim: "",
                interimTranslation: preview), source: source, at: Date(timeIntervalSinceReferenceDate: 600))
        }
        send("До включения.")
        start()
        send("", preview: "Черновик.")
        send("Ответ.", source: .microphone)
        send("Привет")
        precondition(output.lines.isEmpty)
        send(" всем!")
        precondition(output.lines == ["Привет всем!"])
        send("Старая фраза")
        model.stopVoice()
        start()
        send("Новая фраза.")
        guard output.lines == ["Привет всем!", "Новая фраза."] else {
            print("FAIL stale provider fragment after stopping and restarting dubbing")
            exit(1)
        }
        send("Отменено")
        model.isTranslationEnabled = false
        precondition(model.providerVoiceText.isEmpty && model.providerVoiceTask == nil)
        model.isTranslationEnabled = true
        start()
        send("Провайдер")
        model.switchToSpeechara(remaining: nil, generation: model.streamingSessionGeneration)
        precondition(model.providerVoiceText.isEmpty && model.providerVoiceTask == nil)
        model.stopVoice()
        print("PASS provider dubbing, microphone and preview exclusion, stop, restart and fallback")
    }

    static func checkLiveMeeting() {
        checkProviderDubbing()
        checkPersonalProvider()
        checkEcho()
        let suite = "ai.speechara.tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SubtitleViewModel(defaults: defaults)
        defer { model.meetingHistoryAutosaveTask?.cancel() }
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        let system = DeepgramTranscriptResult(
            transcript: "Remote", speechFinal: false, source: .system,
            start: start.addingTimeInterval(1)
        )
        let local = DeepgramTranscriptResult(
            transcript: "Local", speechFinal: false, source: .microphone, start: start
        )
        // Delayed mic handshake. Both providers report mono channel zero.
        model.applyDeepgramEvent(.interim(system))
        model.applyDeepgramEvent(.interim(local))
        precondition(model.liveTranscriptEntries.map(\.source) == [.microphone, .system])
        let ids = model.liveTranscriptEntries.map(\.id)
        model.applyDeepgramEvent(.final(system))
        model.applyDeepgramEvent(.final(system))
        model.applyDeepgramEvent(.final(.init(
            transcript: "Local answer", speechFinal: true, source: .microphone, start: start
        )))
        precondition(model.liveTranscriptEntries.map(\.source) == [.system])
        model.applyDeepgramEvent(.final(.init(
            transcript: "Remote question", speechFinal: true, source: .system, start: system.start
        )))
        precondition(model.transcriptEntries.map(\.id) == ids)
        precondition(model.transcriptForAnswerAssist() == "[YOU] Local answer\n[REMOTE] Remote question")
        model.applyTranslationEvent(.completed(ids[1], "Вопрос"))
        model.applyTranslationEvent(.completed(ids[0], "Ответ"))
        precondition(model.translationEntries.map(\.source) == [.microphone, .system])
        let blocks = model.meetingHistoryTranscriptBlocks()
        let translations = model.meetingHistoryTranslationBlocks(from: blocks)
        precondition(blocks.map(\.text) == ["Local answer", "Remote question"])
        precondition(translations.map(\.text) == ["Ответ", "Вопрос"])
        precondition(translations.map(\.transcriptBlockId) == blocks.map(\.id))
        let restored = SubtitleViewModel(defaults: defaults)
        precondition(restored.transcriptForAnswerAssist() == model.transcriptForAnswerAssist())
        precondition(restored.translationEntries.map(\.id) == ids)
        precondition(model.originalVolume == 0.25)
        model.originalVolume = 0
        precondition(SubtitleViewModel(defaults: defaults).originalVolume == 0)
        model.setLiveDubbing(true)
        precondition(!model.isVoiceEnabled)
        model.isSystemAudioListening = true
        model.isTranslationEnabled = true
        model.isTranslationAvailable = true
        model.excludesOwnAudio = true
        model.setLiveDubbing(true)
        precondition(model.isVoiceEnabled && model.voice != nil && !model.isSpeakingTranslation)
        let firstVoice = model.voice
        model.setLiveDubbing(true)
        precondition(model.voice === firstVoice)
        model.originalVolume = 0.46
        model.setLiveDubbing(false)
        precondition(model.voice == nil && model.mix == nil && model.isSystemAudioListening)
        precondition(model.isTranslationEnabled && model.isTranslationAvailable)
        precondition(SubtitleViewModel(defaults: defaults).originalVolume == 0.46)
        model.excludesOwnAudio = false
        model.setLiveDubbing(true)
        precondition(!model.isVoiceEnabled && model.voice == nil && model.voiceMessage != nil)
        model.excludesOwnAudio = true
        model.isTranslationEnabled = false
        model.isTranslationAvailable = false
        model.setLiveDubbing(true)
        precondition(model.isVoiceEnabled && model.isTranslationEnabled && model.translationPreparationTask != nil)
        model.translationPreparationTask?.cancel()
        model.stopVoice()
        precondition(model.voice == nil && model.mix == nil && !model.isSpeakingTranslation)
        print("PASS live dubbing toggle, saved original volume, feedback protection and retry")
        model.markBillingUsageStartedIfNeeded()
        let first = model.billingUsageIntervalStartedAt
        model.isMicrophoneListening = true
        model.markBillingUsageStartedIfNeeded()
        precondition(first != nil && first == model.billingUsageIntervalStartedAt)
        model.billingUsageIntervalStartedAt = start
        model.meetingHistoryEndedAt = start.addingTimeInterval(16)
        precondition(model.makeBillingUsageEventIfNeeded()?.durationSeconds == 16)
        precondition(model.makeBillingUsageEventIfNeeded() == nil)
        print("PASS overlapping turns, translation, history, draft restore and one usage interval")
    }
}

@MainActor
private final class TestDubbingOutput: TranslationAudioOutput {
    var lines = [String]()
    func prepare(language: String) throws {}
    func play(_ text: String, catchingUp: Bool, completion: @escaping (Bool) -> Void) {
        lines.append(text)
        completion(true)
    }
    func stop() {}
}

@main
struct LiveMeetingTests {
    @MainActor static func main() { SubtitleViewModel.checkLiveMeeting() }
}
