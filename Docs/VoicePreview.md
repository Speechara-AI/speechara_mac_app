# Speechara Voice Preview for macOS

The preview includes the archived macOS 2.0.9 (33) patch based on `7364c5d`. This branch builds `SpeecharaVoice.app` with bundle ID `ai.speechara.mac.voicepreview`. It has its own settings, sandbox and Keychain service names. Sparkle startup and update UI are disabled. The bundle has no public appcast URL or global `speechara://` handler. Google uses a session-scoped callback. Do not ship this branch. Keep standard releases on the production branch. Both distribution scripts stop before performing any work.

This isolation covers the application and distribution. The normal Speechara backend, account limits and meeting history still apply when signed in. Use the existing `SPEECHARA_AUTH_BASE_URL` override and a test account for staging. A separate login and system audio permission may be required.

The System theme follows macOS. Selecting Light or Dark overrides that choice for the preview only. During listening, the floating window appears when the main window is minimized, hidden or fully covered. Showing any part of the main window dismisses the floating window. Hide completely keeps both windows hidden until the user restores Speechara.

## Try the local voice

1. Run the Speechara scheme from this worktree on macOS 14.2 or later. Choose headphones as the default sound output and start with the microphone off.
2. In meeting setup, enable Live translation and select the target language. Speak translation is optional. While listening, use Dubbing in the main or floating window. In a transcript-only session, select a language beside Dubbing before enabling it. This starts live text translation too. Switching off Dubbing stops speech and leaves text translation running.
3. Play a sample lecture in another app. Move Original between 0%, 25% (default) and 100% during a phrase. This sets how much of the original you hear while the Mac speaks. Check that the level returns smoothly in pauses and the slider setting survives relaunch.
4. Confirm that each translated line plays once, that the transcript and local recording receive the original at full level without the Mac voice, and that disabling Dubbing mid-phrase stops playback immediately. Re-enable it and confirm that previously queued lines stay silent.
5. Test overlapping speakers, microphone-only speech, an unsupported voice, pause/resume and unplugging headphones. Measure median and p95 time from the end of a phrase to its first audible translation and count skipped lines.

Ducking affects other applications playing through the first stream of the default output, including alerts on that stream. It does not change the system volume. A second private [Core Audio tap](https://developer.apple.com/documentation/coreaudio/catapmutebehavior) excludes Speechara and uses mutedWhenTapped. Speechara plays a local copy with a gain ramp. At 100% no new monitor is started. After a short pause the monitor closes. A missing output, stalled stream or output change stops the monitor and displays a warning. Toggle Dubbing off and on to retry. The original transcription and recording tap stays independent.

The Mac uses [AVSpeechSynthesizer](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/write%28_%3Atobuffercallback%3A%29) to render translated text to PCM for in-process playback. Only completed translations for newly closed system turns qualify. There is no additional AI request, voice fee, Premium entitlement or saved voice profile. Translation still requires the existing online service. The existing turn finalizer can wait 2.2 seconds for a pause. Interim previews can change and are never read aloud.

The preview speeds up when behind. A line that has waited over eight seconds since source turn closure is skipped for audio only, with full text retained. This is a provisional listening trade-off, to be measured on real lectures. The player waits for actual playback completion. A timeout, missing voice or inability to exclude the app's own output leaves subtitles available. Select a supported voice or restart listening with speech enabled after checking the audio device.

## Premium experiment, not enabled

Send just the system channel before mixing, through a Speechara backend relay. Keep provider keys off the Mac. Check entitlement, language support and available seconds before opening the provider stream. Reserve and settle usage server-side by meeting, stream and sequence number, reconcile against provider usage, and prevent reconnects from billing the same interval twice. Show the remaining allowance. On failure or depletion, stop the paid stream, keep captions and offer Mac speech. Never silently upgrade to paid audio.

| Provider | Audio path | Indicative USD for one hour |
| --- | --- | --- |
| [OpenAI Realtime Translate](https://developers.openai.com/cookbook/examples/voice_solutions/realtime_translation_guide) | Resample to 24 kHz PCM16, preserve silence, receive continuous translated audio and text. Russian is one of 13 output languages. Voice adaptation follows changes of speaker. | [0.034 per minute](https://developers.openai.com/api/docs/models/gpt-realtime-translate) × 60 = 2.04 |
| [Gemini 4 Live Translate](https://docs.cloud.google.com/gemini/platform/models/gemini/4-live-translate) | Accepts existing 16 kHz mono PCM16. Returns 24 kHz PCM16. Supports over 70 languages and can mirror the speaker or use a preset voice. | [0.0053 per input minute and 0.0315 per output minute](https://aistudio.google.com/docs/pricing#gemini-4-live-translate), about 2.21 for 60 minutes each |

These are provider estimates checked on 2026-12-18, excluding infrastructure and any separate caption pipeline. Compare translated text quality, lag, actual billed input/output time and speaker transitions on the same consented recording. For a second test, use provider transcripts instead of running two translation pipelines. Avoid a separate cloning pipeline until it demonstrates a benefit. Persistent custom voices would need explicit speaker enrollment and consent.

## Microphone attribution

During live transcription, a microphone result can appear as **Me** only when its time range overlaps speech detected on the selected input. The preview uses Core Audio voice activity detection when available. Otherwise it classifies half-second windows locally with Sound Analysis. The detector recognizes speech from anyone within microphone range. The input meter and optional recording remain independent of this check.

To verify with headphones, leave the microphone enabled while listening to a remote speaker in silence. Check that only the remote transcript appears. Speak a short reply and check that it appears once as **Me**. Switch the microphone off and back on, then repeat.

## Checks

- `Scripts/test_voice.sh` exercises the playback queue with a fake output and controlled time.
- `Scripts/test_voice.sh Detection` checks the fallback classifier with generated background noise and synthesized Russian and English speech without opening the microphone.
- `Scripts/test_voice.sh Mix` checks level changes, stereo balance, ramp timing, bypass and output failure without accessing other apps.
- `Scripts/test_voice.sh Monitor` uses an isolated, silent process tap to test pauses, a stopped engine and recovery on macOS 14.2 or newer.
- `Scripts/test_voice.sh Playback` checks Core Audio process resolution and real English and Russian speech with a muted test mixer. It needs the voices and a working output device. It does not capture a meeting.
- `Scripts/test_auth_security.sh` and `Scripts/test_history_persistence.sh` check mocked login and history.
- `Scripts/test_auth_code.sh` tests the six code cells in AppKit.
- `Scripts/test_audio_sources.sh` and `Scripts/test_live_meeting.sh` check audio, deadline handling, translation and usage with synthetic data.
- `Scripts/test_listening_windows.sh` runs in a macOS desktop session. It creates temporary windows, including one titled Speechara Voice Preview, and checks partial coverage, full coverage, minimize, restore, background mode and delayed creation.
