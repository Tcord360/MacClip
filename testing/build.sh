#!/bin/bash
# Builds the test program: the module's own sources without MacMod's.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/testing
xcrun -sdk macosx swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-name MacClipTest \
  ClipCrypto.swift ClipServer.swift ClipSync.swift ClipSettingsView.swift NetInfo.swift testing/main.swift \
  -o build/testing/macclip-test
