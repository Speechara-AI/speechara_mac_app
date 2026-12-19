# Speechara Voice Preview for macOS

The preview includes the archived macOS 2.0.9 (33) patch based on `7364c5d`. This branch builds `SpeecharaVoice.app` with bundle ID `ai.speechara.mac.voicepreview`. It has its own settings, sandbox and Keychain service names. Sparkle startup and update UI are disabled. The bundle has no public appcast URL or global `speechara://` handler. Google uses a session-scoped callback. Do not ship this branch. Keep standard releases on the production branch. Both distribution scripts stop before performing any work.

This isolation covers the application and distribution. The normal Speechara backend, account limits and meeting history still apply when signed in. Use the existing `SPEECHARA_AUTH_BASE_URL` override and a test account for staging. A separate login and system audio permission may be required.

The System theme follows macOS. Selecting Light or Dark overrides that choice for the preview only. During listening, the floating window appears when the main window is minimized, hidden or fully covered. Showing any part of the main window dismisses the floating window. Hide completely keeps both windows hidden until the user restores Speechara.

## Try the local voice

1. Run the Speechara scheme from this worktree on macOS 14.2 or later. Choose headphones as the Mac's default sound output. The preview follows system output, including a switch back to speakers. It does not reduce original sound volume.
2. In meeting setup, enable Live translation, select the target language and enable Speak translation. Start with the microphone off. The speaker toggle in the translation panel can stop playback or enable it for upcoming lines.
3. Play a sample lecture in another app. Verify that translated lines are spoken once, the voice is absent from transcripts and local recordings, and stopping the meeting immediately stops speech. Compare with microphone-only speech, an unsupported target voice and a pause/resume.
4. Test two speakers and overlapping turns with headphones. Check behavior when unplugging headphones. Measure median and p95 time from the end of a spoken phrase to its first audible translation, number of skipped lines and relative loudness before considering a wider test.

The Mac uses [AVSpeechSynthesizer](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/write%28_%3Atobuffercallback%3A%29) to render translated text to PCM for in-process playback. Only completed translations for newly closed system turns qualify. There is no additional AI request, voice fee, Premium entitlement or saved voice profile. Translation still requires the existing online service. The existing turn finalizer can wait 2.2 seconds for a pause. Interim previews can change and are never read aloud.

The preview speeds up when behind. A line that has waited over eight seconds since source turn closure is skipped for audio only, with full text retained. This is a provisional listening trade-off, to be measured on real lectures. The player waits for actual playback completion. A timeout, missing voice or inability to exclude the app's own output leaves subtitles available. Select a supported voice or restart listening with speech enabled after checking the audio device.

## Premium experiment, not enabled

Send just the system channel before mixing, through a Speechara backend relay. Keep provider keys off the Mac. Check entitlement, language support and available seconds before opening the provider stream. Reserve and settle usage server-side by meeting, stream and sequence number, reconcile against provider usage, and prevent reconnects from billing the same interval twice. Show the remaining allowance. On failure or depletion, stop the paid stream, keep captions and offer Mac speech. Never silently upgrade to paid audio.

| Provider | Audio path | Indicative USD for one hour |
| --- | --- | --- |
| [OpenAI Realtime Translate](https://developers.openai.com/cookbook/examples/voice_solutions/realtime_translation_guide) | Resample to 24 kHz PCM16, preserve silence, receive continuous translated audio and text. Russian is one of 13 output languages. Voice adaptation follows changes of speaker. | [0.034 per minute](https://developers.openai.com/api/docs/models/gpt-realtime-translate) × 60 = 2.04 |
| [Gemini 4 Live Translate](https://docs.cloud.google.com/gemini/platform/models/gemini/4-live-translate) | Accepts existing 16 kHz mono PCM16. Returns 24 kHz PCM16. Supports over 70 languages and can mirror the speaker or use a preset voice. | [0.0053 per input minute and 0.0315 per output minute](https://aistudio.google.com/docs/pricing#gemini-4-live-translate), about 2.21 for 60 minutes each |

These are provider estimates checked on 2026-12-18, excluding infrastructure and any separate caption pipeline. Compare translated text quality, lag, actual billed input/output time and speaker transitions on the same consented recording. For a second test, use provider transcripts instead of running two translation pipelines. Avoid a separate cloning pipeline until it demonstrates a benefit. Persistent custom voices would need explicit speaker enrollment and consent.

## Checks

- `Scripts/test_voice.sh` exercises the playback queue with a fake output and controlled time.
- `Scripts/test_voice.sh Playback` checks Core Audio process resolution and real English and Russian speech with a muted test mixer. It needs the voices and a working output device. It does not capture a meeting.
- `Scripts/test_auth_security.sh` and `Scripts/test_history_persistence.sh` check mocked login and history.
- `Scripts/test_auth_code.sh` tests the six code cells in AppKit.
- `Scripts/test_audio_sources.sh` and `Scripts/test_live_meeting.sh` check audio, deadline handling, translation and usage with synthetic data.
- `Scripts/test_listening_windows.sh` runs in a macOS desktop session. It creates temporary windows, including one titled Speechara Voice Preview, and checks partial coverage, full coverage, minimize, restore, background mode and delayed creation.
