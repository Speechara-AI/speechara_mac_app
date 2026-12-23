#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/speechara-voice.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
sources=(Speechara/Services/{SystemAudioCaptureService,OriginalAudioMix}.swift "Tests/SpokenTranslation/${1:-Queue}.swift")
if [[ ${1:-} == Detection ]]; then
    sources+=(Speechara/Services/MicrophoneCaptureService.swift Tests/AudioSources/MicrophoneDetectionTests.swift)
fi
if [[ ${1:-} == Monitor ]]; then
    # Fail closed if the production tap or mixer setup changes. Only tap our silent test process.
    sed 's/excludingProcesses: \[ownID\]/processes: [ownID]/' "${sources[0]}" > "$tmp/Capture.swift"
    grep -Fq 'CATapDescription(processes: [ownID], deviceUID: monitor.deviceUID' "$tmp/Capture.swift"
    sed '/engine.attach(node)/a\
        engine.mainMixerNode.outputVolume = 0
' "${sources[1]}" > "$tmp/Mix.swift"
    grep -Fq 'engine.mainMixerNode.outputVolume = 0' "$tmp/Mix.swift"
    cat "${sources[2]}" >> "$tmp/Mix.swift"
    sources=("$tmp/Capture.swift" "$tmp/Mix.swift")
fi
xcrun swiftc -target "$(uname -m)-apple-macosx13.0" -parse-as-library Tests/SpokenTranslation/Support.swift \
    Speechara/Services/{MixedAudioStreamMixer,AudioChunkEncoder,AudioSampleBufferConverter,SpokenTranslation}.swift \
    "${sources[@]}" -o "$tmp/test"
"$tmp/test"
