#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/speechara-live-meeting.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT
sed '/^@MainActor/,$d' Speechara/SpeecharaApp.swift > "$test_dir/Diagnostics.swift"
cat Speechara/ViewModels/SubtitleViewModel.swift Tests/LiveMeeting/Harness.swift > "$test_dir/Meeting.swift"
services=()
for file in Speechara/Services/*.swift; do
    [[ $file == */SpeecharaUpdateController.swift ]] || services+=("$file")
done
xcrun swiftc -swift-version 5 -enable-bare-slash-regex -parse-as-library -j 6 \
    "${services[@]}" Speechara/ViewModels/SpeakingNotesStore.swift \
    "$test_dir/Diagnostics.swift" "$test_dir/Meeting.swift" -o "$test_dir/live-meeting"
"$test_dir/live-meeting"
