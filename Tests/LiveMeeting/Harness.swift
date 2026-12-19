
// Appended to SubtitleViewModel.swift by test_live_meeting.sh to exercise
// private event handlers without starting capture, authentication or a call.
extension SubtitleViewModel {
    static func checkLiveMeeting() {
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
        model.isSystemAudioListening = true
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

@main
struct LiveMeetingTests {
    @MainActor static func main() { SubtitleViewModel.checkLiveMeeting() }
}
