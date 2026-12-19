#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/speechara-windows.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -parse-as-library Speechara/Views/ListeningWindows.swift \
    Tests/ListeningWindows/ListeningWindowsTests.swift -o "$tmp/test"
"$tmp/test"
