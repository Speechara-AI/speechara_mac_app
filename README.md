# Speechara Voice Preview

This worktree is for local development of spoken translation. See [Voice Preview](Docs/VoicePreview.md) for setup, tests and the Premium proposal. The standard installation, packaging and distribution instructions below refer to the production app. This preview uses a different app name, does not check for updates and cannot publish releases through its scripts.

# Speechara

Minimal native macOS SwiftUI MVP for a future live subtitles and translation tool.

## What this MVP does

- Shows a single macOS window built with SwiftUI.
- Requests macOS screen and system audio recording permission when needed.
- Requests microphone permission when you turn the microphone on during a live session.
- Opens a pre-start setup sheet before each listening session.
- Streams system and microphone audio independently through the authenticated Speechara proxy. Both mono streams share one recognition session ID.
- Opens the primary stream at start and the other on its first signal. Each stream preserves 200 ms before sound and 800 ms after it, then sends only KeepAlive during silence.
- Uses one translation session for both speakers, with previews and final translations keyed by turn.
- Optionally saves a mixed `.m4a` recording that includes pauses.
- Shows a live subtitle preview plus committed transcript lines and translated text in the UI.
- Displays the latest saved M4A path in the UI.

## Project structure

```text
Speechara.xcodeproj/        Xcode project
Speechara/
  SpeecharaApp.swift        App entry point
  Views/
    ContentView.swift              Main window UI
  ViewModels/
    SubtitleViewModel.swift        UI state, capture lifecycle, and Deepgram events
  Services/
    AudioSampleBufferConverter.swift Shared CMSampleBuffer -> PCM helpers
    AudioChunkEncoder.swift        Converts captured audio to 16 kHz mono linear16 chunks
    DeepSeekTranslationService.swift Stateless chat-completions translator with session history
    LiveTranscriptionSession.swift Audio gates, source routing and shared meeting deadlines
    DeepgramLiveTranscriptionService.swift Per-source queue, recovery and result timing
    DeepgramSocket.swift           Authorized WebSocket transport
    LocalAudioRecordingService.swift Writes optional local recordings from the mixed audio stream
    M4AAudioFileWriter.swift       Writes optional local M4A recordings during capture
    MicrophoneCaptureService.swift Captures microphone audio with a Core Audio input unit
    MixedAudioStreamMixer.swift    Mixes unfiltered audio for local recording
    SystemAudioCaptureService.swift Core Audio process tap and capture lifecycle
README.md
```

## How to open and run in Xcode

1. Install the full Xcode app on macOS if it is not installed yet.
2. Open `Speechara.xcodeproj` in Xcode.
3. Select the `Speechara` scheme.
4. Press `Cmd+R` or use `Product > Run`.

Sign in to Speechara for live transcription. Run `./Scripts/test_audio_sources.sh` on macOS to check mono packets, silence filtering, recovery and M4A recording with synthetic audio. Run `./Scripts/test_live_meeting.sh` to check turn attribution, translation, history and usage accounting. Both suites run without an account or microphone.

For permission-sensitive local testing, set `SPEECHARA_INSTALL_LOCAL_APP=1` in the build environment. Each opted-in Debug build replaces the previous test copy in a folder excluded from Spotlight:

```bash
"$HOME/Library/Application Support/Speechara Local Build.noindex/Speechara.app"
```

That fixed path is the recommended app to launch when testing screen/system audio permissions, because macOS TCC can behave inconsistently with temporary app bundles inside Xcode `DerivedData`. For manual builds with `xcodebuild -derivedDataPath`, use a directory ending in `.noindex` to keep extra build products out of Spotlight.

Optional terminal helpers:

```bash
open Speechara.xcodeproj
```

If terminal builds point to Command Line Tools instead of full Xcode, switch the active developer directory after installing Xcode:

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

After one successful Debug build in Xcode, you can launch the stable installed copy with:

```bash
open "$HOME/Library/Application Support/Speechara Local Build.noindex/Speechara.app"
```

## How to build a standard DMG installer

To produce a drag-to-install `.dmg` that includes the app on the left and an `Applications` shortcut on the right, run:

```bash
./Scripts/create_dmg.sh
```

From Xcode you can also select the shared `Package DMG` scheme and press `Product > Build` (`Cmd+B`). That scheme builds the Release app, verifies Developer ID notarization, packages the DMG, and then reveals the finished file in Finder without opening the image.

DMG packaging is distribution-strict by default: the `.app` must be signed with `Developer ID Application` and must have a stapled notarization ticket before it is copied into the image. If the ticket is missing, the script submits the app with `xcrun notarytool submit --wait`, staples the accepted ticket, validates Gatekeeper, and only then creates the DMG. Configure notarization once with:

```bash
xcrun notarytool store-credentials speechara-notary \
  --apple-id your-apple-id@example.com \
  --team-id P7FFVJWCKW \
  --password app-specific-password
```

Then package an exported app with:

```bash
./Scripts/create_dmg.sh --app /absolute/path/to/Speechara.app --skip-build --notary-profile speechara-notary
```

Use `--skip-notarization` only for local-only test images.

The script builds the `Release` app, generates a simple installer background, configures the Finder window layout, and writes the final artifact to:

```bash
build/dmg/Speechara.dmg
```

Useful options:

```bash
./Scripts/create_dmg.sh --unsigned
./Scripts/create_dmg.sh --app /absolute/path/to/Speechara.app --skip-build
./Scripts/create_dmg.sh --app /absolute/path/to/Speechara.app --skip-build --notary-profile speechara-notary
./Scripts/create_dmg.sh --no-layout
./Scripts/create_dmg.sh --reveal
```

Notes:

- `--no-layout` is useful in headless CI because the standard Finder layout step uses `osascript`.
- Even without the custom layout step, the generated image still contains the `Applications` shortcut for manual drag-and-drop install.
- For external distribution, sign and notarize the `.app` before shipping the DMG so Gatekeeper warnings stay minimal.
