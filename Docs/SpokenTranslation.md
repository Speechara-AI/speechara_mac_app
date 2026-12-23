# Spoken translation for macOS

Speechara 2.1.0 includes optional on-device speech in the standard macOS app. Use the Speechara scheme, the existing account and the [standard Sparkle release process](AutoUpdates.md). The separate experimental build is retired.

The System theme follows macOS. Selecting Light or Dark overrides that choice. During listening, the floating window appears when the main window is minimized, hidden or fully covered. Showing any part of the main window dismisses the floating window. Hide completely keeps both windows hidden until the user restores Speechara.

## Try the local voice

1. Run the Speechara scheme from this worktree on macOS 14.2 or later. Choose headphones as the default sound output and start with the microphone off.
2. In meeting setup, enable Live translation and select the target language. Speak translation is optional. While listening, use Dubbing in the main or floating window. In a transcript-only session, select a language beside Dubbing before enabling it. This starts live text translation too. Switching off Dubbing stops speech and leaves text translation running.
3. Play a sample lecture in another app. Move Original between 0%, 25% (default) and 100% during a phrase. This sets how much of the original you hear while the Mac speaks. Check that the level returns smoothly in pauses and the slider setting survives relaunch.
4. Confirm that each translated line plays once, that the transcript and local recording receive the original at full level without the Mac voice, and that disabling Dubbing mid-phrase stops playback immediately. Re-enable it and confirm that previously queued lines stay silent.
5. Test overlapping speakers, microphone-only speech, an unsupported voice, pause/resume and unplugging headphones. Measure median and p95 time from the end of a phrase to its first audible translation and count skipped lines.

Ducking affects other applications playing through the first stream of the default output, including alerts on that stream. It does not change the system volume. A second private [Core Audio tap](https://developer.apple.com/documentation/coreaudio/catapmutebehavior) excludes Speechara and uses mutedWhenTapped. Speechara plays a local copy with a gain ramp. At 100% no new monitor is started. After a short pause the monitor closes. A missing output, stalled stream or output change stops the monitor and displays a warning. Toggle Dubbing off and on to retry. The original transcription and recording tap stays independent.

The Mac uses [AVSpeechSynthesizer](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/write%28_%3Atobuffercallback%3A%29) to render translated text to PCM for in-process playback. Speechara reads completed translations for new system turns. With a personal provider it groups confirmed translation fragments until punctuation, a pause or the length limit. There is no additional AI request, voice fee, Premium entitlement or saved voice profile. Translation still requires the existing online service. The existing turn finalizer can wait 2.2 seconds for a pause. Interim previews can change and are never read aloud.

Speechara speeds up when behind. A line that has waited over eight seconds since source turn closure is skipped for audio only, with full text retained. This is a provisional listening trade-off, to be measured on real lectures. The player waits for actual playback completion. A timeout, missing voice or inability to exclude the app's own output leaves subtitles available. Select a supported voice or restart listening with speech enabled after checking the audio device.

## Microphone attribution

During live transcription, a microphone result can appear as **Me** only when its time range overlaps speech detected on the selected input. Speechara uses Core Audio voice activity detection when available. Otherwise it classifies half-second windows locally with Sound Analysis. The detector recognizes speech from anyone within microphone range. The input meter and optional recording remain independent of this check.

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
- `Scripts/test_listening_windows.sh` runs in a macOS desktop session. It creates temporary windows, including one titled Speechara, and checks partial coverage, full coverage, minimize, restore, background mode and delayed creation.
