#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
TEST_BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/speechara-audio-tests.XXXXXX")
trap 'rm -rf "$TEST_BUILD_DIR"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library \
  Speechara/Services/AudioChunkEncoder.swift \
  Speechara/Services/AudioSampleBufferConverter.swift \
  Speechara/Services/SystemAudioCaptureService.swift \
  Speechara/Services/MicrophoneCaptureService.swift \
  Speechara/Services/LocalAudioRecordingService.swift \
  Speechara/Services/M4AAudioFileWriter.swift \
  Speechara/Services/MixedAudioStreamMixer.swift \
  Speechara/Services/SpeechProvider.swift \
  Speechara/Services/DeepgramSocket.swift \
  Speechara/Services/LiveTranscriptionSession.swift \
  Speechara/Services/DeepgramLiveTranscriptionService.swift \
  Tests/AudioSources/*.swift \
  -o "$TEST_BUILD_DIR/audio-tests"
"$TEST_BUILD_DIR/audio-tests"
