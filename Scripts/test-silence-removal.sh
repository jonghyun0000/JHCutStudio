#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/probe-common.sh
export DEVELOPER_DIR="${JHCUT_DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
JHCUT_SILENCE_COMPILER="$DEVELOPER_DIR/usr/bin/swiftc"
if [[ ! -x "$JHCUT_SILENCE_COMPILER" ]]; then JHCUT_SILENCE_COMPILER="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"; fi
JHCUT_SILENCE_SDK="${JHCUT_SDK:-$DEVELOPER_DIR/SDKs/MacOSX26.5.sdk}"
if [[ ! -d "$JHCUT_SILENCE_SDK" ]]; then JHCUT_SILENCE_SDK="$(xcrun --show-sdk-path)"; fi
"$JHCUT_SILENCE_COMPILER" -swift-version 5 -target "$(uname -m)-apple-macos14.0" -sdk "$JHCUT_SILENCE_SDK" -O -g -parse-as-library \
  -I "$build_dir" -L "$build_dir" -lJHCutCore -Xlinker -rpath -Xlinker @executable_path \
  Tests/ProbeWorkspace.swift Tests/SilenceRemovalProbe.swift -o "$build_dir/SilenceRemovalProbe"
exec "$build_dir/SilenceRemovalProbe" "${1:-Artifacts/SilenceRemovalProbe}"
