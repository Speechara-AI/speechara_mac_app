#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/speechara-code.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -parse-as-library Speechara/Views/SixDigitCodeInput.swift Tests/AuthCode/CodeRowTests.swift -o "$tmp/test"
"$tmp/test"
