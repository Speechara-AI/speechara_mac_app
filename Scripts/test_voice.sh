#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/speechara-voice.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macosx13.0" -parse-as-library Tests/SpokenTranslation/Support.swift Speechara/Services/MixedAudioStreamMixer.swift \
    Speechara/Services/{AudioChunkEncoder,AudioSampleBufferConverter,SystemAudioCaptureService}.swift \
    Speechara/Services/SpokenTranslation.swift "Tests/SpokenTranslation/${1:-Queue}.swift" -o "$tmp/test"
"$tmp/test"
