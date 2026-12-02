#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/probe-common.sh
export DEVELOPER_DIR="${JHCUT_DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
compiler="$(xcrun --sdk macosx --find swiftc)"
sdk="${JHCUT_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
"$compiler" -swift-version 5 -target "$(uname -m)-apple-macos14.0" -sdk "$sdk" -O -g -parse-as-library -I "$build_dir" -L "$build_dir" -lJHCutCore -Xlinker -rpath -Xlinker @executable_path \
 App/EditorModel.swift App/EditorProductivity.swift App/EditorWorkflow.swift App/EditorQuality.swift \
 App/EditorTransitions.swift App/EditorSpeedTools.swift App/EditorGeneratedMedia.swift App/ChromaColorConversion.swift \
 Validation/Fixtures.swift Validation/MediaInspection.swift Tests/ProbeWorkspace.swift Tests/ExportRecoveryProbe.swift -o "$build_dir/ExportRecoveryProbe"
exec "$build_dir/ExportRecoveryProbe" "${1:-Artifacts/ExportRecovery}"
